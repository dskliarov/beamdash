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
      label: Keyword.get(opts, :label, "#{method |> to_string() |> String.upcase()} #{url}"),
      method: method,
      url: url,
      url_parts: url_parts,
      headers: Keyword.get(opts, :headers, []),
      body: text,
      content_type: Keyword.get(opts, :content_type, "application/json"),
      expect: Keyword.get(opts, :expect, 200..299),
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
    concurrency = Keyword.get(opts, :concurrency, 1)
    duration_ms = Keyword.fetch!(opts, :duration_ms)
    rate = Keyword.get(opts, :rate)
    validate!(steps, concurrency, duration_ms)
    validate_rate!(rate)

    HTTP.ensure_profile(concurrency)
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
          Task.async(fn -> worker(indexed, deadline, owner, pace, %{}) end)
        end)
        |> Task.await_many(:infinity)
        |> Enum.reduce(%{}, &merge/2)

      elapsed_ms = now_ms() - started

      %{
        elapsed_ms: elapsed_ms,
        concurrency: concurrency,
        rate: rate,
        steps: summarize(indexed, acc, elapsed_ms)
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
      ssl: sslmode_of(url) != :disable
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
    %{
      step: step,
      label: Keyword.get(opts, :label, step.label),
      concurrency: Keyword.get(opts, :concurrency, 1),
      duration_ms: Keyword.get(opts, :duration_ms, 10_000),
      rate: Keyword.get(opts, :rate)
    }
  end

  @doc """
  Runs `phases` one after another, each with its own workers, duration and
  rate; a phase starts when the one before it has ended. Stops early when the
  `:owner` is gone. Returns `%{elapsed_ms, phases: [...]}`, one entry per
  phase run, with its settings and its step's numbers.
  """
  def run_plan(phases, opts \\ [])

  def run_plan(phases, opts) when is_list(phases) and phases != [] do
    owner = Keyword.get(opts, :owner)
    started = now_ms()

    done =
      Enum.reduce_while(phases, [], fn phase, acc ->
        if alive?(owner) do
          result =
            run([phase.step],
              concurrency: phase.concurrency,
              duration_ms: phase.duration_ms,
              rate: phase.rate,
              owner: owner
            )

          entry = %{
            label: phase.label,
            concurrency: phase.concurrency,
            duration_ms: phase.duration_ms,
            rate: phase.rate,
            elapsed_ms: result.elapsed_ms,
            step: hd(result.steps)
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

  # The step a call runs: its generators drawn now. Public for the tests.
  @doc false
  def resolve(step), do: step |> resolve_url() |> resolve_fields()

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

  defp worker(indexed, deadline, owner, pace, acc) do
    due = due_us(pace)

    cond do
      now_ms() >= deadline or not alive?(owner) -> acc
      due && div(due, 1000) >= deadline -> acc
      true -> worker_pass(indexed, deadline, owner, pace, due, acc)
    end
  end

  defp worker_pass(indexed, deadline, owner, pace, due, acc) do
    if due, do: sleep_until(due)
    lag = if due, do: max(now_us() - due, 0), else: 0

    acc =
      Enum.reduce(indexed, acc, fn {step, i}, acc ->
        if now_ms() >= deadline do
          acc
        else
          {us, outcome} = :timer.tc(fn -> execute(step) end)
          record(acc, i, outcome, us + lag)
        end
      end)

    worker(indexed, deadline, owner, next_pace(pace), acc)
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
  defp execute(%{driver: driver} = step) do
    case driver.run(resolve(step)) do
      :ok -> :ok
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, {:bad_return, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Latencies go into a histogram keyed by their first three significant
  # digits (the bucket's lower bound, under 0.1% below the value), so memory
  # grows with the spread of latencies, not with the number of calls.
  @empty %{ok: 0, errors: 0, hist: %{}, max_us: 0, last_error: nil}

  defp record(acc, i, outcome, us) do
    s = Map.get(acc, i, @empty)
    s = %{s | hist: Map.update(s.hist, bucket(us), 1, &(&1 + 1)), max_us: max(s.max_us, us)}

    s =
      case outcome do
        :ok -> %{s | ok: s.ok + 1}
        {:error, reason} -> %{s | errors: s.errors + 1, last_error: inspect(reason)}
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
        last_error: y.last_error || x.last_error
      }
    end)
  end

  ## Results

  defp summarize(indexed, acc, elapsed_ms) do
    Enum.map(indexed, fn {step, i} ->
      s = Map.get(acc, i, @empty)
      calls = s.ok + s.errors
      sampled? = map_size(s.hist) > 0

      %{
        label: step.label,
        ok: s.ok,
        errors: s.errors,
        rps: if(elapsed_ms > 0, do: Float.round(calls * 1000 / elapsed_ms, 1), else: 0.0),
        p50_us: percentile(s.hist, 0.50),
        p99_us: percentile(s.hist, 0.99),
        max_us: if(sampled?, do: s.max_us, else: nil),
        last_error: s.last_error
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
  is the active plugins' drivers, `[{name, module}]`. Returns `{:ok, phases}`
  for `run_plan/2`, or `{:error, message}` that names the step.
  """
  def from_plan(steps, node, plugin_drivers \\ []) do
    case ordered(steps) do
      [] ->
        {:error, "Add at least one step."}

      entries when length(entries) > @form_max_steps ->
        {:error, "A scenario has at most #{@form_max_steps} steps."}

      entries ->
        entries
        |> Enum.with_index(1)
        |> Enum.reduce_while({:ok, []}, fn {entry, n}, {:ok, acc} ->
          case form_phase(entry, node, plugin_drivers) do
            {:ok, phase} -> {:cont, {:ok, [phase | acc]}}
            {:error, message} -> {:halt, {:error, "Step #{n}: #{message}"}}
          end
        end)
        |> case do
          {:ok, phases} -> {:ok, Enum.reverse(phases)}
          error -> error
        end
    end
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

  defp form_phase(entry, node, drivers) do
    with {:ok, opts} <- step_opts(entry),
         {:ok, step} <- form_step(entry, node, drivers) do
      label = String.trim(entry["label"] || "")
      opts = if label == "", do: opts, else: Keyword.put(opts, :label, label)
      {:ok, phase(step, opts)}
    end
  end

  defp step_opts(entry) do
    with {:ok, concurrency} <-
           whole(entry["concurrency"], 1..@form_max_concurrency, "Concurrency"),
         {:ok, seconds} <- whole(entry["duration"], 1..@form_max_seconds, "Duration (seconds)"),
         {:ok, rate} <- form_rate(entry["rate"]) do
      {:ok, [concurrency: concurrency, duration_ms: seconds * 1000] ++ rate}
    end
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
         {:ok, expect} <- form_expect(entry["expect"]) do
      body = form_body(entry["body"])
      build(fn -> http(method, url, body: body, expect: expect) end)
    end
  end

  # JSON with generators is kept as a term, so its generators are drawn per
  # call; any other body is sent as the text typed.
  defp form_body(text) do
    case String.trim(text || "") do
      "" ->
        nil

      body ->
        case Jason.decode(body) do
          {:ok, term} when is_map(term) or is_list(term) ->
            if Gen.dynamic?(term), do: term, else: body

          _ ->
            body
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
