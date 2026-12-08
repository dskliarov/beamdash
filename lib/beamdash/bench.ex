defmodule Beamdash.Bench do
  @moduledoc """
  Load scenarios: a list of steps run by N concurrent workers for a fixed
  time, with latency and error counts per step.

      steps = [
        Bench.rpc(node, :erlang, :statistics, [:run_queue]),
        Bench.http(:get, "http://127.0.0.1:4000/health", expect: 200)
      ]
      Bench.run(steps, concurrency: 10, duration_ms: 30_000)

  Each worker runs every step in order, again and again, until the
  duration is up. A call already running when time runs out is finished,
  and the steps after it in that pass are skipped. Each step is timed
  around its driver's `run/1` (`Beamdash.Bench.Driver`), and the latency
  counts for failed calls too.

  Load from here goes over beamdash's own connection, so the RPC steps
  share the one distribution link to the node. Keep concurrency modest
  when measuring that node.
  """

  alias Beamdash.Bench.{Gen, HTTP, RPC, SQL}

  @max_concurrency 200
  @default_timeout 5_000

  @type step :: map()

  @doc "An Erlang RPC step, run through `Beamdash.Bench.RPC`."
  def rpc(node, mod, fun, args, opts \\ [])
      when is_atom(node) and is_atom(mod) and is_atom(fun) and is_list(args) do
    step = %{
      driver: RPC,
      label: Keyword.get(opts, :label, "#{inspect(mod)}.#{fun}/#{length(args)}"),
      node: node,
      mod: mod,
      fun: fun,
      args: args,
      timeout: Keyword.get(opts, :timeout, @default_timeout)
    }

    with_templates(step, args: args)
  end

  @doc """
  An HTTP(S) step, run through `Beamdash.Bench.HTTP`. Options: `:headers`
  (a list of `{name, value}`), `:body` with `:content_type`, `:expect` (a
  status or a range; 2xx by default), `:timeout` (ms), `:label`.
  """
  def http(method, url, opts \\ [])
      when method in [:get, :head, :post, :put, :patch, :delete] and is_binary(url) do
    uri = URI.parse(url)
    body = Keyword.get(opts, :body)

    unless uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
      raise ArgumentError, "not an http(s) URL: #{inspect(url)}"
    end

    unless is_nil(body) or
             (method in [:post, :put, :patch] and
                (is_binary(body) or is_map(body) or is_list(body))) do
      raise ArgumentError, "a :body (text, or JSON with generators) needs POST, PUT or PATCH"
    end

    # A HEAD response has no body, so a check on its body could never pass
    case Keyword.get(opts, :check) do
      nil ->
        :ok

      check when is_binary(check) and check != "" and method != :head ->
        :ok

      _ ->
        raise ArgumentError,
              "a :check is text the body must contain, and needs a method with a body"
    end

    # a JSON body (a map or list) is sent as text; its generators are drawn per call
    text = if is_binary(body) or is_nil(body), do: body, else: Jason.encode!(Gen.validate!(body))

    # {{$int:1,9}} placeholders in the URL are drawn per call and URI-encoded
    url_parts =
      case Gen.template(url) do
        {:ok, parts} -> parts
        {:error, message} -> raise ArgumentError, message
      end

    step = %{
      driver: HTTP,
      label:
        Keyword.get(opts, :label, "#{method |> to_string() |> String.upcase()} #{unsecret(url)}"),
      method: method,
      url: url,
      url_parts: url_parts,
      headers: template_headers(Keyword.get(opts, :headers, [])),
      body: text,
      content_type: Keyword.get(opts, :content_type, "application/json"),
      expect: Keyword.get(opts, :expect, 200..299),
      check: Keyword.get(opts, :check),
      timeout: Keyword.get(opts, :timeout, @default_timeout)
    }

    with_templates(step, body: body)
  end

  @doc """
  A PostgreSQL step, run through `Beamdash.Bench.SQL`: `url` is a
  `postgres://` URL, `query` is SQL with `$1`, `$2`, ... placeholders, and
  `params` fill them. Options: `:label`, `:timeout` (ms). The label defaults to
  the start of the query, never the URL, which holds the password.
  """
  def sql(url, query, params \\ [], opts \\ [])
      when is_binary(url) and is_binary(query) and is_list(params) do
    unless String.starts_with?(url, ["postgres://", "postgresql://"]) do
      raise ArgumentError, "not a postgres URL"
    end

    query = String.trim(query)

    if query == "", do: raise(ArgumentError, "the SQL query is empty")

    sslmode_of(url)

    step = %{
      driver: SQL,
      label: Keyword.get(opts, :label, String.slice(query, 0, 60)),
      url: url,
      query: query,
      params: params,
      timeout: Keyword.get(opts, :timeout, @default_timeout)
    }

    with_templates(step, params: params)
  end

  @doc """
  Runs `steps` with `concurrency` workers for `duration_ms`. Returns
  `%{elapsed_ms, concurrency, steps: [...]}`, where each step's entry has
  `:label`, `:ok`, `:errors`, `:rps`, `:p50_us`, `:p99_us`, `:max_us` and
  `:last_error`.
  """
  def run(steps, opts \\ []) do
    stages = Keyword.get(opts, :stages)
    rate = Keyword.get(opts, :rate)

    {concurrency, duration_ms} =
      if stages,
        do: stages_shape!(stages),
        else: {Keyword.get(opts, :concurrency, 1), Keyword.fetch!(opts, :duration_ms)}

    validate!(steps, concurrency, duration_ms)
    validate_rate!(rate)
    if stages && rate, do: raise(ArgumentError, "stages cannot be combined with a rate")

    if Enum.any?(steps, &(&1.driver == HTTP)), do: HTTP.ensure_profile(concurrency)
    pools = start_pools(steps, concurrency)

    try do
      steps = Enum.map(steps, &with_pool(&1, pools))
      owner = Keyword.get(opts, :owner)
      indexed = Enum.with_index(steps)
      started = now_ms()
      deadline = started + duration_ms

      acc =
        0..(concurrency - 1)
        |> Enum.map(fn k ->
          pace = pace(rate, concurrency, k)
          gate = if stages, do: {k, stages}
          Task.async(fn -> worker(indexed, started, deadline, owner, pace, gate, %{}) end)
        end)
        |> Task.await_many(:infinity)
        |> Enum.reduce(%{}, &merge/2)

      elapsed_ms = now_ms() - started

      %{
        elapsed_ms: elapsed_ms,
        concurrency: concurrency,
        rate: rate,
        steps: indexed |> summarize(acc, elapsed_ms) |> with_workers(stages, concurrency)
      }
    after
      stop_pools(pools)
    end
  end

  # One pool per distinct SQL URL. A pool that cannot start is kept as an
  # error, so each call of its steps reports why instead of the run failing.
  # If starting one raises, the pools already started are stopped first.
  defp start_pools(steps, concurrency) do
    steps
    |> Enum.filter(&(&1.driver == SQL))
    |> Enum.map(& &1.url)
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn url, pools ->
      Map.put(pools, url, start_pool(url, concurrency, pools))
    end)
  end

  defp start_pool(url, concurrency, started) do
    case Postgrex.start_link([pool_size: concurrency] ++ pg_options(url)) do
      {:ok, pool} -> pool
      {:error, reason} -> {:error, Exception.format_banner(:error, reason)}
    end
  rescue
    e ->
      stop_pools(started)
      reraise e, __STACKTRACE__
  end

  # The URL's parts as Postgrex options (it takes no URL itself). Parts the URL
  # lacks are left out, so Postgrex's own defaults apply.
  defp pg_options(url) do
    uri = URI.parse(url)

    {user, password} =
      case String.split(uri.userinfo || "", ":", parts: 2) do
        [user, password] -> {URI.decode(user), URI.decode(password)}
        [user] -> {URI.decode(user), nil}
        _ -> {nil, nil}
      end

    database = uri.path |> Kernel.||("") |> String.trim_leading("/") |> URI.decode()

    [
      hostname: uri.host,
      port: uri.port,
      username: user,
      password: password,
      database: if(database == "", do: nil, else: database),
      ssl: tls_options(sslmode_of(url))
    ]
    |> Enum.reject(&(elem(&1, 1) in [nil, ""]))
    |> Enum.reject(&(&1 == {:ssl, false}))
  end

  # `sslmode` from the URL's query. Any mode but "disable" turns TLS on, and
  # Postgrex then checks the server certificate and host name (stricter than
  # libpq's "require"). Other modes are refused, not ignored.
  @sslmodes ~w(disable allow prefer require verify-ca verify-full)
  defp sslmode_of(url) do
    query = URI.parse(url).query || ""

    case URI.decode_query(query)["sslmode"] do
      nil -> :disable
      mode when mode in @sslmodes -> if mode == "disable", do: :disable, else: :tls
      other -> raise ArgumentError, "unknown sslmode #{inspect(other)}"
    end
  end

  # TLS checks the certificate chain and the host name, as the HTTP driver does
  defp tls_options(:disable), do: false

  defp tls_options(:tls) do
    [
      verify: :verify_peer,
      depth: 5,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  defp with_pool(%{driver: SQL, url: url} = step, pools), do: Map.put(step, :pool, pools[url])
  defp with_pool(step, _pools), do: step

  # Each pool is stopped on its own, so one that is already gone does not keep
  # the others running.
  defp stop_pools(pools) do
    for {_url, pool} <- pools, is_pid(pool) do
      try do
        Process.unlink(pool)
        GenServer.stop(pool, :normal)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc """
  The step of a plan, with its own settings: `:concurrency`, `:duration_ms`
  and `:rate` (as `run/2`), and a `:label` (the step's own by default).
  """
  def phase(step, opts \\ []) do
    stages = Keyword.get(opts, :stages)

    {concurrency, duration_ms} =
      if stages,
        do: stages_shape!(stages),
        else: {Keyword.get(opts, :concurrency, 1), Keyword.get(opts, :duration_ms, 10_000)}

    %{
      step: step,
      label: Keyword.get(opts, :label, step.label),
      concurrency: concurrency,
      duration_ms: duration_ms,
      rate: Keyword.get(opts, :rate),
      stages: stages,
      thresholds: Keyword.get(opts, :thresholds, %{})
    }
  end

  @doc """
  Runs `phases` one after another, each with its own workers, duration and
  rate; a phase starts when the one before it has ended. Stops early when the
  `:owner` is gone. `:on_phase` is called as `fun.(n, total, phase)` just before
  phase `n` of `total` starts. Returns `%{elapsed_ms, phases: [...]}`, one entry per
  phase run, with its settings and its step's numbers.
  """
  def run_plan(phases, opts \\ [])

  def run_plan(phases, opts) when is_list(phases) and phases != [] do
    owner = Keyword.get(opts, :owner)
    on_phase = Keyword.get(opts, :on_phase, fn _n, _total, _phase -> :ok end)
    started = now_ms()
    total = length(phases)

    done =
      Enum.reduce_while(Enum.with_index(phases, 1), [], fn {phase, n}, acc ->
        if alive?(owner) do
          on_phase.(n, total, phase)

          result =
            run([phase.step],
              concurrency: phase.concurrency,
              duration_ms: phase.duration_ms,
              rate: phase.rate,
              stages: phase.stages,
              owner: owner
            )

          entry = %{
            label: phase.label,
            concurrency: phase.concurrency,
            duration_ms: phase.duration_ms,
            rate: phase.rate,
            stages: phase.stages,
            elapsed_ms: result.elapsed_ms,
            step: hd(result.steps),
            thresholds: judge(phase.thresholds, hd(result.steps))
          }

          {:cont, [entry | acc]}
        else
          {:halt, acc}
        end
      end)

    %{elapsed_ms: now_ms() - started, phases: Enum.reverse(done)}
  end

  def run_plan(_phases, _opts),
    do: raise(ArgumentError, "a scenario needs at least one step")

  # The fields of a step that hold generators (see Beamdash.Bench.Gen). Each
  # call draws them again: `template` maps a field to its generator term.
  defp with_templates(step, fields) do
    templates =
      for {field, term} <- fields, Gen.dynamic?(Gen.validate!(term)), into: %{}, do: {field, term}

    Map.put(step, :template, templates)
  end

  # A header value may hold generators, such as {{$env:API_TOKEN}}: a value with one is kept
  # as its parts, and is drawn again for every call, as the URL is.
  defp template_headers(headers) do
    Enum.map(headers, fn {name, value} ->
      case Gen.template(value) do
        {:ok, [text]} when is_binary(text) -> {name, text}
        {:ok, parts} -> {name, parts}
        {:error, message} -> raise ArgumentError, message
      end
    end)
  end

  # The step a call runs: its generators drawn now. Public for the tests.
  @doc false
  def resolve(step), do: step |> resolve_url() |> resolve_headers() |> resolve_fields()

  defp resolve_headers(%{driver: HTTP, headers: headers} = step) do
    headers =
      Enum.map(headers, fn
        {name, parts} when is_list(parts) ->
          value =
            Enum.map_join(parts, fn
              text when is_binary(text) -> text
              term -> to_string(Gen.generate(term))
            end)

          # a line break in a drawn value (from a CRLF file, say) would split or malform the request
          if String.match?(value, ~r/[\r\n\0]/),
            do:
              raise(ArgumentError, "a header value has a line break or NUL, after its references")

          {name, value}

        header ->
          header
      end)

    %{step | headers: headers}
  end

  defp resolve_headers(step), do: step

  defp resolve_url(%{url_parts: parts} = step) do
    url =
      Enum.map_join(parts, fn
        text when is_binary(text) -> text
        # encoded, so a drawn value cannot add a "/", "?" or "#" to the URL
        term -> URI.encode(to_string(Gen.generate(term)), &URI.char_unreserved?/1)
      end)

    %{step | url: url}
  end

  defp resolve_url(step), do: step

  defp resolve_fields(%{template: templates} = step) when map_size(templates) > 0 do
    Enum.reduce(templates, step, fn {field, term}, acc ->
      value = Gen.generate(term)
      Map.put(acc, field, if(field == :body, do: Jason.encode!(value), else: value))
    end)
  end

  defp resolve_fields(step), do: step

  ## Workers

  # Closed loop (no rate): a worker starts its next pass as soon as the last
  # one ends. Open loop (`rate` passes a second in all): worker k is due to
  # start a pass every `interval` µs, staggered by k. A worker still runs its
  # passes one after another, so when a pass ends after the next one was due,
  # that pass starts at once and its lag is added to the latency of each call
  # in it. A slow node then shows as slow calls rather than as fewer of them.
  defp pace(nil, _concurrency, _k), do: nil

  defp pace(rate, concurrency, k) do
    interval = div(concurrency * 1_000_000, rate)
    {interval, now_us() + div(k * interval, concurrency)}
  end

  # How long a worker waits before it checks its stage again
  @idle_ms 10

  # A worker with a stage gate `{k, stages}` runs only while the stages' target is above
  # k. Otherwise it waits, so the workers above the target are idle for that time.
  defp worker(indexed, started, deadline, owner, pace, gate, acc) do
    due = due_us(pace)

    cond do
      now_ms() >= deadline or not alive?(owner) -> acc
      not active?(gate, started) -> idle(indexed, started, deadline, owner, pace, gate, acc)
      due && div(due, 1000) >= deadline -> acc
      true -> worker_pass(indexed, started, deadline, owner, pace, gate, due, acc)
    end
  end

  defp idle(indexed, started, deadline, owner, pace, gate, acc) do
    Process.sleep(@idle_ms)
    worker(indexed, started, deadline, owner, pace, gate, acc)
  end

  defp active?(nil, _started), do: true
  defp active?({k, stages}, started), do: k < target_at(stages, now_ms() - started)

  # The workers wanted at `t` ms into a run. Each stage ramps in a straight line from the
  # target before it (0 at the start) to its own target, then the next stage begins.
  defp target_at(stages, t), do: target_at(stages, t, 0)

  defp target_at([], _t, _from), do: 0

  defp target_at([{ms, to} | rest], t, from) do
    if t < ms,
      do: from + ramp(to - from, t, ms),
      else: target_at(rest, t - ms, to)
  end

  # A rise rounds up, so it reaches its peak before the stage ends (when the rise is less than
  # the stage's milliseconds). A fall truncates toward zero, so it keeps the higher count
  # until the stage ends.
  defp ramp(delta, t, ms) when delta > 0, do: div(delta * t + ms - 1, ms)
  defp ramp(delta, t, ms), do: div(delta * t, ms)

  # A URL without its userinfo, query and fragment, for labels that are shown and stored.
  defp unsecret(url) do
    url
    |> URI.parse()
    |> Map.merge(%{userinfo: nil, query: nil, fragment: nil})
    |> URI.to_string()
  end

  # Peak workers and total milliseconds of a list of `{ms, workers}` stages.
  defp stages_shape!([_ | _] = stages) do
    valid? =
      Enum.all?(stages, fn
        {ms, w} -> is_integer(ms) and ms >= 1 and is_integer(w) and w >= 0
        _ -> false
      end)

    peak = if valid?, do: stages |> Enum.map(&elem(&1, 1)) |> Enum.max(), else: 0

    unless valid? and peak >= 1,
      do:
        raise(
          ArgumentError,
          "each stage is {ms, workers} with ms >= 1 and workers >= 0, and one must be at least 1"
        )

    {peak, stages |> Enum.map(&elem(&1, 0)) |> Enum.sum()}
  end

  defp stages_shape!(_stages), do: raise(ArgumentError, "stages need at least one stage")

  defp worker_pass(indexed, started, deadline, owner, pace, gate, due, acc) do
    if due, do: sleep_until(due)
    lag = if due, do: max(now_us() - due, 0), else: 0

    acc =
      Enum.reduce(indexed, acc, fn {step, i}, acc ->
        if now_ms() >= deadline do
          acc
        else
          {us, outcome} = timed(step)

          # a call that was not sent (its generator could not be drawn) backs off, so the worker
          # does not spin through failures
          if us == nil, do: Process.sleep(100)

          record(acc, i, outcome, if(us, do: us + lag), second(started, deadline))
        end
      end)

    worker(indexed, started, deadline, owner, next_pace(pace), gate, acc)
  end

  # The second of the run a call ends in. A call that ends after the deadline counts in the
  # run's last second, so that second is not cut short by the calls that finish late.
  defp second(started, deadline) do
    last = max(div(deadline - started - 1, 1000), 0)
    min(div(now_ms() - started, 1000), last)
  end

  defp due_us(nil), do: nil
  defp due_us({_interval, due}), do: due

  defp next_pace(nil), do: nil
  defp next_pace({interval, due}), do: {interval, due + interval}

  defp sleep_until(due) do
    case div(due - now_us(), 1000) do
      ms when ms > 0 -> Process.sleep(ms)
      _ -> :ok
    end
  end

  defp validate_rate!(nil), do: :ok

  defp validate_rate!(rate) when is_integer(rate) and rate in 1..10_000,
    do: :ok

  defp validate_rate!(_rate),
    do: raise(ArgumentError, "rate must be 1 to 10000 passes a second")

  # Drivers return :ok or {:error, reason}; {:ok, _} (as from a plugin's
  # driver) counts as ok, and anything else is an error, not a crash.
  # The latency is the call's alone: the generators are drawn before the clock starts. A
  # generator that cannot be drawn is that call's error, with no latency (nil). The plan checks
  # at its start that every generator can be drawn (see check_drawable/1), so this is only for a
  # value that changes during the run.
  defp timed(step) do
    case prepare(step) do
      {:ok, ready} -> :timer.tc(fn -> execute(ready) end)
      {:error, _} = error -> {nil, error}
    end
  end

  defp prepare(step) do
    {:ok, resolve(step)}
  rescue
    # a generator that cannot be drawn, such as an unset environment variable
    e in ArgumentError -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp execute(%{driver: driver} = step) do
    case driver.run(step) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:check, passed?} when is_boolean(passed?) -> {:check, passed?}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:bad_return, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Latencies go into a histogram keyed by their first three significant
  # digits (the bucket's lower bound, under 0.1% below the value), so memory
  # grows with the spread of latencies, not with the number of calls.
  # `ticks` holds, per second of the run, {calls, errors, total_us, max_us, sampled}: the series the
  # run's graphs are drawn from.
  @empty %{
    ok: 0,
    errors: 0,
    hist: %{},
    max_us: 0,
    min_us: nil,
    sum_us: 0,
    last_error: nil,
    ticks: %{},
    checks_total: 0,
    checks_passed: 0
  }

  # A check is a named assertion on a response that is ok: it never adds an error.
  # Its outcome is `{:check, passed?}`.
  # `us` is nil for a call that was not sent: it counts as an error, but has no latency sample.
  defp record(acc, i, outcome, us, sec) do
    s = Map.get(acc, i, @empty)
    errors = if match?({:error, _}, outcome), do: 1, else: 0
    latency = us || 0

    # `sampled` counts the calls that have a latency; the average divides by those only
    sampled = if us, do: 1, else: 0

    tick = fn {calls, errs, total, most, n} ->
      {calls + 1, errs + errors, total + latency, max(most, latency), n + sampled}
    end

    s = %{s | ticks: Map.update(s.ticks, sec, tick.({0, 0, 0, 0, 0}), tick)}

    s =
      if us,
        do: %{
          s
          | hist: Map.update(s.hist, bucket(us), 1, &(&1 + 1)),
            max_us: max(s.max_us, us),
            min_us: if(s.min_us, do: min(s.min_us, us), else: us),
            sum_us: s.sum_us + us
        },
        else: s

    s =
      case outcome do
        :ok ->
          %{s | ok: s.ok + 1}

        {:check, passed?} ->
          %{
            s
            | ok: s.ok + 1,
              checks_total: s.checks_total + 1,
              checks_passed: s.checks_passed + if(passed?, do: 1, else: 0)
          }

        {:error, reason} ->
          %{s | errors: s.errors + 1, last_error: inspect(reason)}
      end

    Map.put(acc, i, s)
  end

  defp bucket(us) when us < 1000, do: us

  defp bucket(us) do
    scale = Integer.pow(10, length(Integer.digits(us)) - 3)
    div(us, scale) * scale
  end

  defp merge(a, b) do
    Map.merge(a, b, fn _i, x, y ->
      %{
        ok: x.ok + y.ok,
        errors: x.errors + y.errors,
        hist: Map.merge(x.hist, y.hist, fn _bucket, p, q -> p + q end),
        max_us: max(x.max_us, y.max_us),
        min_us: min_of(x.min_us, y.min_us),
        sum_us: x.sum_us + y.sum_us,
        last_error: y.last_error || x.last_error,
        checks_total: x.checks_total + y.checks_total,
        checks_passed: x.checks_passed + y.checks_passed,
        ticks:
          Map.merge(x.ticks, y.ticks, fn _sec, {c1, e1, t1, m1, n1}, {c2, e2, t2, m2, n2} ->
            {c1 + c2, e1 + e2, t1 + t2, max(m1, m2), n1 + n2}
          end)
      }
    end)
  end

  ## Results

  defp min_of(nil, y), do: y
  defp min_of(x, nil), do: x
  defp min_of(x, y), do: min(x, y)

  defp summarize(indexed, acc, elapsed_ms) do
    Enum.map(indexed, fn {step, i} ->
      s = Map.get(acc, i, @empty)
      calls = s.ok + s.errors
      # the calls with a latency: the histogram holds one count for each
      sampled = s |> Map.get(:hist, %{}) |> Map.values() |> Enum.sum()
      sampled? = map_size(s.hist) > 0

      %{
        label: step.label,
        ok: s.ok,
        errors: s.errors,
        rps: if(elapsed_ms > 0, do: Float.round(calls * 1000 / elapsed_ms, 1), else: 0.0),
        error_rate: if(calls > 0, do: Float.round(s.errors * 100 / calls, 2), else: 0.0),
        min_us: if(sampled?, do: s.min_us, else: nil),
        avg_us: if(sampled > 0, do: round(s.sum_us / sampled), else: nil),
        p50_us: percentile(s.hist, 0.50),
        p90_us: percentile(s.hist, 0.90),
        p95_us: percentile(s.hist, 0.95),
        p99_us: percentile(s.hist, 0.99),
        max_us: if(sampled?, do: s.max_us, else: nil),
        last_error: s.last_error,
        checks_total: s.checks_total,
        checks_passed: s.checks_passed,
        check_pct:
          if(s.checks_total > 0,
            do: Float.round(s.checks_passed * 100 / s.checks_total, 2),
            else: nil
          ),
        series: series(s.ticks)
      }
    end)
  end

  # Each second of a step's series also carries the workers that were wanted in it: the
  # fixed count, or the stages' target halfway through the second.
  defp with_workers(steps, stages, concurrency) do
    Enum.map(steps, fn step ->
      series =
        Enum.map(step.series, fn point ->
          Map.put(point, :workers, workers_at(point.sec, stages, concurrency))
        end)

      %{step | series: series}
    end)
  end

  defp workers_at(_sec, nil, concurrency), do: concurrency
  defp workers_at(sec, stages, _concurrency), do: target_at(stages, sec * 1000 + 500)

  # One entry per second from the start to the last second with a call; seconds with no
  # call are zero, so the graph has no gaps.
  defp series(ticks) when map_size(ticks) == 0, do: []

  defp series(ticks) do
    last = ticks |> Map.keys() |> Enum.max()

    Enum.map(0..last, fn sec ->
      {calls, errors, total, most, sampled} = Map.get(ticks, sec, {0, 0, 0, 0, 0})

      %{
        sec: sec,
        calls: calls,
        errors: errors,
        avg_ms: if(sampled > 0, do: Float.round(total / sampled / 1000, 2), else: 0.0),
        max_ms: Float.round(most / 1000, 2)
      }
    end)
  end

  defp percentile(hist, _p) when map_size(hist) == 0, do: nil

  defp percentile(hist, p) do
    total = hist |> Map.values() |> Enum.sum()
    rank = max(trunc(Float.ceil(p * total)), 1)
    walk(Enum.sort(hist), rank, 0)
  end

  defp walk([{value, count} | rest], rank, seen) do
    seen = seen + count
    if seen >= rank or rest == [], do: value, else: walk(rest, rank, seen)
  end

  defp validate!([_ | _] = steps, concurrency, duration_ms) do
    unless Enum.all?(steps, &is_map_key(&1, :driver)) do
      raise ArgumentError, "every step must come from Bench.rpc/5, Bench.http/3 or Bench.sql/4"
    end

    unless is_integer(concurrency) and concurrency in 1..@max_concurrency do
      raise ArgumentError, "concurrency must be 1..#{@max_concurrency}"
    end

    unless is_integer(duration_ms) and duration_ms > 0 do
      raise ArgumentError, "duration_ms must be a positive integer"
    end

    :ok
  end

  defp validate!(_, _, _), do: raise(ArgumentError, "a scenario needs at least one step")

  ## The Bench page's form

  @form_max_concurrency 50
  @form_max_seconds 60
  @form_max_steps 20
  @methods %{
    "get" => :get,
    "head" => :head,
    "post" => :post,
    "put" => :put,
    "patch" => :patch,
    "delete" => :delete
  }

  @doc """
  Builds a scenario from the Bench page's form: a list of step entries, in
  order (Phoenix sends them as a map of index to entry). Each entry has:

    * `"type"`: `"rpc"`, `"http"`, `"sql"` or `"plugin"`
    * `"concurrency"` (1 to 50), `"duration"` (seconds, 1 to 60) and `"rate"`
      (passes a second, blank for as fast as possible)
    * `"label"`, optional
    * the fields of its type: `"module"`, `"function"`, `"args"` for RPC;
      `"method"`, `"url"`, `"body"`, `"expect"` for HTTP; `"url"`, `"query"`,
      `"params"` for SQL; `"driver"`, `"args"` for a plugin driver

  The JSON fields may hold generators (`Beamdash.Bench.Gen`). `plugin_drivers`
  is the active plugins' drivers, `[{name, module}]`. `nodes` lists the connected
  nodes: an RPC step with `"targets" => "all"` runs on each of them, one phase per
  node. An RPC step with `"targets" => "round_robin"` is one phase whose calls go to
  the nodes in turn. Returns `{:ok, phases}`
  for `run_plan/2`, or `{:error, message}` that names the step.
  """
  def from_plan(steps, node, plugin_drivers \\ [], nodes \\ []) do
    case ordered(steps) do
      [] ->
        {:error, "Add at least one step."}

      entries when length(entries) > @form_max_steps ->
        {:error, "A scenario has at most #{@form_max_steps} steps."}

      entries ->
        entries
        |> Enum.with_index(1)
        |> Enum.reduce_while({:ok, []}, fn {entry, n}, {:ok, acc} ->
          case form_phases(entry, node, plugin_drivers, nodes) do
            {:ok, phases} -> {:cont, {:ok, [phases | acc]}}
            {:error, message} -> {:halt, {:error, "Step #{n}: #{message}"}}
          end
        end)
        |> case do
          {:ok, groups} -> groups |> Enum.reverse() |> Enum.concat() |> check_drawable()
          error -> error
        end
    end
  end

  # A generator that cannot be drawn now, such as an unset environment variable, is refused
  # before the run starts, instead of failing every call of the step.
  defp check_drawable(phases) do
    Enum.find_value(phases, {:ok, phases}, &undrawable/1)
  end

  defp undrawable(phase) do
    resolve(phase.step)
    nil
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  defp ordered(steps) when is_map(steps) do
    steps
    |> Enum.sort_by(fn {key, _} -> index(key) end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.filter(&is_map/1)
  end

  defp ordered(steps) when is_list(steps), do: Enum.filter(steps, &is_map/1)
  defp ordered(_steps), do: []

  defp index(key) do
    case Integer.parse(to_string(key)) do
      {n, ""} -> n
      _ -> 0
    end
  end

  # An RPC step sent to all connected nodes is one phase per node, run one after another.
  # Round robin is one phase whose calls take the nodes in turn.
  defp form_phases(entry, node, drivers, nodes) do
    if round_robin?(entry, nodes) do
      with {:ok, phase} <- form_phase(entry, node, drivers, false, nodes), do: {:ok, [phase]}
    else
      targets = targets(entry, node, nodes)
      multi? = length(targets) > 1

      targets
      |> Enum.reduce_while({:ok, []}, fn target, {:ok, acc} ->
        case form_phase(entry, target, drivers, multi?) do
          {:ok, phase} -> {:cont, {:ok, [phase | acc]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, phases} -> {:ok, Enum.reverse(phases)}
        error -> error
      end
    end
  end

  defp round_robin?(%{"type" => "rpc", "targets" => "round_robin"}, [_ | _]), do: true
  defp round_robin?(_entry, _nodes), do: false

  defp rotate(step, nil), do: step

  defp rotate(step, nodes),
    do: Map.merge(step, %{nodes: nodes, rotor: :atomics.new(1, signed: false)})

  defp targets(%{"type" => "rpc", "targets" => "all"}, _node, [_ | _] = nodes), do: nodes
  defp targets(_entry, node, _nodes), do: [node]

  # `rotation` is the connected nodes of a round robin step (nil otherwise)
  defp form_phase(entry, node, drivers, multi?, rotation \\ nil) do
    with {:ok, opts} <- step_opts(entry),
         {:ok, step} <- form_step(entry, node, drivers),
         :ok <- check_threshold_needs_check(opts, step) do
      step = rotate(step, rotation)

      label = String.trim(entry["label"] || "")

      label =
        cond do
          not multi? -> label
          label == "" -> "#{step.label} on #{node}"
          true -> "#{label} on #{node}"
        end

      opts = if label == "", do: opts, else: Keyword.put(opts, :label, label)
      {:ok, phase(step, opts)}
    end
  end

  # A minimum check rate on a step with no check could never be met
  defp check_threshold_needs_check(opts, step) do
    cond do
      is_nil(get_in(opts, [:thresholds, :check_pct])) ->
        :ok

      is_binary(Map.get(step, :check)) ->
        :ok

      true ->
        {:error, "Min checks needs a check: set Check on this step, or leave Min checks blank."}
    end
  end

  defp step_opts(entry) do
    with {:ok, stages} <- form_stages(entry["stages"]),
         {:ok, shape} <- form_shape(stages, entry),
         {:ok, p95_ms} <- optional_whole(entry["max_p95_ms"], 1..600_000, "Max p95 (ms)"),
         {:ok, error_pct} <- optional_whole(entry["max_errors"], 0..100, "Max errors (%)"),
         {:ok, check_pct} <- optional_whole(entry["min_checks"], 0..100, "Min checks (%)") do
      thresholds = %{p95_us: p95_ms && p95_ms * 1000, error_pct: error_pct, check_pct: check_pct}
      {:ok, shape ++ [thresholds: thresholds]}
    end
  end

  # Fixed workers for a duration and an optional rate, or stages that set both
  defp form_shape(nil, entry) do
    with {:ok, concurrency} <-
           whole(entry["concurrency"], 1..@form_max_concurrency, "Concurrency"),
         {:ok, seconds} <- whole(entry["duration"], 1..@form_max_seconds, "Duration (seconds)"),
         {:ok, rate} <- form_rate(entry["rate"]) do
      {:ok, [concurrency: concurrency, duration_ms: seconds * 1000] ++ rate}
    end
  end

  defp form_shape(stages, entry) do
    if String.trim(entry["rate"] || "") == "" do
      peak = stages |> Enum.map(&elem(&1, 1)) |> Enum.max()
      total = stages |> Enum.map(&elem(&1, 0)) |> Enum.sum()
      {:ok, [concurrency: peak, duration_ms: total, stages: stages]}
    else
      {:error, "Stages cannot be combined with a rate: leave Rate blank."}
    end
  end

  # "10:5 30:20" is 10 seconds ramping to 5 workers, then 30 seconds ramping to 20.
  # Blank means no stages. The total is in milliseconds, as the stages list is.
  defp form_stages(value) do
    case String.split(String.trim(value || ""), ~r/[\s,]+/, trim: true) do
      [] ->
        {:ok, nil}

      parts ->
        parsed = Enum.map(parts, &parse_stage/1)

        cond do
          Enum.any?(parsed, &(&1 == :error)) ->
            {:error, "Stages look like 10:5 30:20 (seconds:workers), separated by spaces."}

          Enum.any?(parsed, fn {s, w} ->
            s < 1 or s > @form_max_seconds or w > @form_max_concurrency
          end) ->
            {:error,
             "Each stage is 1 to #{@form_max_seconds} seconds and 0 to #{@form_max_concurrency} workers."}

          Enum.sum(Enum.map(parsed, &elem(&1, 0))) > @form_max_seconds ->
            {:error, "Stages can run #{@form_max_seconds} seconds in all."}

          Enum.all?(parsed, fn {_s, w} -> w == 0 end) ->
            {:error, "At least one stage needs workers above 0."}

          true ->
            {:ok, Enum.map(parsed, fn {s, w} -> {s * 1000, w} end)}
        end
    end
  end

  defp parse_stage(part) do
    case Regex.run(~r/\A(\d+):(\d+)\z/, part) do
      [_, s, w] -> {String.to_integer(s), String.to_integer(w)}
      _ -> :error
    end
  end

  # A blank form field means no limit
  defp optional_whole(value, range, name) do
    if String.trim(value || "") == "",
      do: {:ok, nil},
      else: whole(value, range, name)
  end

  # Each limit a step set, checked against the step's numbers: name, pass or fail, and
  # the value it reached, as text. A p95 with no calls at all counts as a fail.
  defp judge(thresholds, step) do
    [
      p95_check(thresholds[:p95_us], step),
      error_check(thresholds[:error_pct], step),
      check_check(thresholds[:check_pct], step)
    ]
    |> Enum.reject(&is_nil/1)
  end

  # A step with no checks has no pass rate, so a minimum on it fails
  defp check_check(nil, _step), do: nil

  defp check_check(min_pct, step) do
    %{
      name: "checks >= #{min_pct}%",
      pass: step.check_pct != nil and step.check_pct >= min_pct,
      actual: if(step.check_pct, do: "#{step.check_pct}%", else: "–")
    }
  end

  defp p95_check(nil, _step), do: nil

  defp p95_check(limit_us, step) do
    %{
      name: "p(95) <= #{div(limit_us, 1000)}ms",
      pass: step.p95_us != nil and step.p95_us <= limit_us,
      actual: if(step.p95_us, do: "#{Float.round(step.p95_us / 1000, 2)}ms", else: "–")
    }
  end

  defp error_check(nil, _step), do: nil

  defp error_check(limit_pct, step) do
    %{
      name: "errors <= #{limit_pct}%",
      pass: step.error_rate <= limit_pct,
      actual: "#{step.error_rate}%"
    }
  end

  # Blank means closed loop: each worker goes as fast as its calls return.
  defp form_rate(value) do
    if String.trim(value || "") == "",
      do: {:ok, []},
      else:
        with({:ok, rate} <- whole(value, 1..10_000, "Rate (passes/s)"), do: {:ok, [rate: rate]})
  end

  defp form_step(entry, node, drivers) do
    case String.trim(entry["type"] || "") do
      "rpc" -> form_rpc(entry, node)
      "http" -> form_http(entry)
      "sql" -> form_sql(entry)
      "plugin" -> form_plugin(entry, drivers)
      _ -> {:error, "Pick a step type: RPC, HTTP, SQL or a plugin driver."}
    end
  end

  defp form_rpc(entry, node) do
    with {:ok, mod} <- form_module(String.trim(entry["module"] || "")),
         {:ok, fun} <- form_atom(String.trim(entry["function"] || ""), "function"),
         {:ok, args} <- json_args(entry["args"], "RPC arguments") do
      build(fn -> rpc(node, mod, fun, args) end)
    end
  end

  defp form_http(entry) do
    url = String.trim(entry["url"] || "")
    method = Map.get(@methods, entry["method"] || "get", :get)

    with :ok <- if(url == "", do: {:error, "Enter the HTTP URL."}, else: :ok),
         {:ok, expect} <- form_expect(entry["expect"]),
         media = form_media(entry["media_type"]),
         {:ok, headers} <- form_headers(entry["headers"]),
         {headers, media} = take_content_type(headers, media, method, entry["body"]),
         {:ok, body} <- form_body(entry["body"], media, method) do
      check = String.trim(entry["check"] || "")
      check = if check == "", do: nil, else: check

      build(fn ->
        http(method, url,
          body: body,
          expect: expect,
          check: check,
          content_type: media,
          headers: headers
        )
      end)
    end
  end

  # The header rows of the form: a map keyed by row index. A name must be a valid token and a
  # value may not hold a line break, so a bad row is reported rather than sent.
  @header_name ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
  defp form_headers(rows) when is_map(rows) do
    rows
    |> Enum.sort_by(fn {key, _} -> index(key) end)
    |> Enum.map(fn {_key, row} -> row end)
    |> Enum.filter(&is_map/1)
    |> Enum.map(&{text(&1["name"]), text(&1["value"])})
    |> Enum.reject(fn {name, value} -> name == "" and value == "" end)
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {{name, value}, n}, {:ok, acc} ->
      cond do
        not Regex.match?(@header_name, name) ->
          {:halt, {:error, "Header #{n}: \"#{name}\" is not a valid header name."}}

        String.contains?(value, ["\r", "\n"]) ->
          {:halt, {:error, "Header #{n}: the value has a line break."}}

        true ->
          {:cont, {:ok, [{name, value} | acc]}}
      end
    end)
    |> case do
      {:ok, headers} -> {:ok, Enum.reverse(headers)}
      error -> error
    end
  end

  defp form_headers(_rows), do: {:ok, []}

  # A Content-Type row sets the media type of a body, so it is not sent twice. With no body
  # it stays a plain header, so the server still gets the type the user typed.
  defp take_content_type(headers, media, method, body) when method in [:post, :put, :patch] do
    {types, rest} =
      Enum.split_with(headers, fn {name, _} -> String.downcase(name) == "content-type" end)

    case {types, text(body)} do
      {[{_, type} | _], present} when type != "" and present != "" -> {rest, type}
      _ -> {headers, media}
    end
  end

  defp take_content_type(headers, media, _method, _body), do: {headers, media}

  # A value from the form is text; anything else (a client sending a map) counts as empty
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  # The media types the form offers, as {value, label}; a value not in the list is JSON
  def media_types,
    do: [
      {"application/json", "JSON"},
      {"text/plain", "Text"},
      {"application/xml", "XML"},
      {"application/x-www-form-urlencoded", "Form (URL encoded)"}
    ]

  defp form_media(value) do
    if value in Enum.map(media_types(), &elem(&1, 0)), do: value, else: "application/json"
  end

  # JSON with generators is kept as a term, so its generators are drawn per call. A JSON
  # media type must hold valid JSON, so a mistake is reported rather than sent; other media
  # types send the text as typed.
  defp form_body(text, media, method) do
    case String.trim(text || "") do
      "" ->
        {:ok, nil}

      # a method without a body gets its text as typed, and http/3 refuses it
      body when method not in [:post, :put, :patch] ->
        {:ok, body}

      body ->
        case Jason.decode(body) do
          {:ok, term} when is_map(term) or is_list(term) ->
            {:ok, if(Gen.dynamic?(term), do: term, else: body)}

          {:ok, _scalar} ->
            {:ok, body}

          {:error, error} when media == "application/json" ->
            {:error, "The body is not valid JSON: #{Exception.message(error)}"}

          {:error, _} ->
            {:ok, body}
        end
    end
  end

  defp form_sql(entry) do
    url = String.trim(entry["url"] || "")

    with {:ok, query} <- form_query(entry["query"]),
         {:ok, params} <- json_args(entry["params"], "SQL parameters") do
      build(fn -> sql(url, query, params) end)
    end
  end

  defp form_plugin(entry, drivers) do
    name = String.trim(entry["driver"] || "")

    case List.keyfind(drivers, name, 0) do
      nil when name == "" ->
        {:error, "Pick a plugin driver."}

      nil ->
        {:error, "No active plugin provides the bench driver #{inspect(name)}."}

      {^name, module} ->
        # without run/1 every call of the driver would fail, so refuse it here
        if Code.ensure_loaded?(module) and function_exported?(module, :run, 1) do
          with {:ok, args} <- plugin_args(entry["plugin_args"]) do
            step = %{driver: module, label: name, args: args, timeout: @default_timeout}
            {:ok, with_templates(step, args: args)}
          end
        else
          {:error, "The bench driver #{inspect(name)} has no run/1 function."}
        end
    end
  end

  defp plugin_args(text) do
    case String.trim(text || "") do
      "" -> build(fn -> %{} end)
      text -> plugin_args_json(text)
    end
  end

  defp plugin_args_json(text) do
    case Jason.decode(text) do
      {:ok, %{} = args} -> build(fn -> Gen.validate!(args) end)
      _ -> {:error, "Plugin driver arguments must be a JSON object, e.g. {}."}
    end
  end

  # Runs a step builder: its ArgumentError is the message for the user.
  defp build(fun) do
    {:ok, fun.()}
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  defp whole(value, range, name) do
    case Integer.parse(String.trim(value || "")) do
      {n, ""} ->
        if n in range,
          do: {:ok, n},
          else: {:error, "#{name} must be #{range.first} to #{range.last}."}

      _ ->
        {:error, "#{name} must be a whole number."}
    end
  end

  defp form_atom("", what), do: {:error, "Enter the RPC #{what}."}

  # Only an atom that already exists is used. Each typed name that became a new
  # atom would stay in the table for good, so a form could exhaust it. A module
  # or function from the node's list has its atom already, so it still works.
  defp form_atom(name, what) when byte_size(name) <= 255 do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError ->
      shown = String.replace_prefix(name, "Elixir.", "")
      {:error, "The RPC #{what} #{inspect(shown)} is not known here. Pick it from the list."}
  end

  defp form_atom(_name, what), do: {:error, "The RPC #{what} is too long."}

  # A module typed in capitals is an Elixir module (Enum is Elixir.Enum).
  defp form_module(name) do
    if name =~ ~r/^[A-Z]/ and byte_size(name) <= 245,
      do: form_atom("Elixir." <> name, "module"),
      else: form_atom(name, "module")
  end

  defp json_args(text, name) do
    case String.trim(text || "") do
      "" ->
        {:ok, []}

      text ->
        case Jason.decode(text) do
          {:ok, list} when is_list(list) -> {:ok, list}
          _ -> {:error, ~s(#{name} must be a JSON list, e.g. [1, "a"].)}
        end
    end
  end

  defp form_query(text) do
    case String.trim(text || "") do
      "" -> {:error, "Enter the SQL query."}
      query -> {:ok, query}
    end
  end

  defp form_expect(text) do
    case String.trim(text || "") do
      "" -> {:ok, 200..299}
      text -> whole(text, 100..599, "Expected status")
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
  defp now_us, do: System.monotonic_time(:microsecond)

  # Without an owner the run goes to its deadline; with one, it also stops
  # once the owner (a LiveView, say) has gone.
  defp alive?(nil), do: true
  defp alive?(pid), do: Process.alive?(pid)
end
