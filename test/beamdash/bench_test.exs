defmodule Beamdash.BenchTest do
  use ExUnit.Case, async: false
  alias Beamdash.Bench

  defmodule Web do
    use Plug.Router
    plug :match
    plug :dispatch

    get "/ok" do
      send_resp(conn, 200, "fine")
    end

    get "/missing" do
      send_resp(conn, 404, "nope")
    end

    post "/echo" do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send_resp(conn, 201, body)
    end

    put "/echo" do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send_resp(conn, 200, body)
    end

    match _ do
      send_resp(conn, 500, "boom")
    end
  end

  setup_all do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    start_supervised!({Bandit, plug: Web, port: port, ip: :loopback, startup_log: false})
    %{base: "http://127.0.0.1:#{port}"}
  end

  defp step(results, label), do: Enum.find(results.steps, &(&1.label == label))

  test "an RPC step counts a returned value as ok and a raised call as an error", %{base: _} do
    steps = [
      Bench.rpc(node(), :erlang, :node, [], label: "node"),
      Bench.rpc(node(), :no_such_module, :fun, [], label: "missing")
    ]

    results = Bench.run(steps, concurrency: 2, duration_ms: 200)

    assert %{ok: ok, errors: 0} = step(results, "node")
    assert ok > 0
    assert %{ok: 0, errors: errors, last_error: last} = step(results, "missing")
    assert errors > 0
    assert last =~ "undef"
  end

  test "an HTTP step is ok for an expected status and an error otherwise", %{base: base} do
    steps = [
      Bench.http(:get, base <> "/ok"),
      Bench.http(:get, base <> "/missing"),
      Bench.http(:get, base <> "/missing", expect: 404, label: "expected 404")
    ]

    results = Bench.run(steps, concurrency: 2, duration_ms: 200)

    assert %{ok: ok, errors: 0} = step(results, "GET #{base}/ok")
    assert ok > 0
    assert %{ok: 0, errors: errors, last_error: last} = step(results, "GET #{base}/missing")
    assert errors > 0
    assert last == inspect({:status, 404})
    assert %{ok: ok404, errors: 0} = step(results, "expected 404")
    assert ok404 > 0
  end

  test "an HTTP step can send a body with its content type", %{base: base} do
    steps = [Bench.http(:post, base <> "/echo", body: ~s({"a":1}), label: "post")]

    results = Bench.run(steps, concurrency: 1, duration_ms: 100)

    assert %{ok: ok, errors: 0} = step(results, "post")
    assert ok > 0
  end

  test "RPC and HTTP steps run in one scenario, in order, with stats per step", %{base: base} do
    steps = [
      Bench.rpc(node(), :erlang, :node, [], label: "rpc"),
      Bench.http(:get, base <> "/ok", label: "http")
    ]

    results = Bench.run(steps, concurrency: 3, duration_ms: 150)

    assert Enum.map(results.steps, & &1.label) == ["rpc", "http"]
    assert results.concurrency == 3

    for s <- results.steps do
      assert s.ok > 0
      assert s.p50_us <= s.p99_us
      assert s.p99_us <= s.max_us
      assert s.rps > 0
    end
  end

  test "a POST without a body and a PUT with one both succeed", %{base: base} do
    steps = [
      Bench.http(:post, base <> "/echo", label: "post-empty"),
      Bench.http(:put, base <> "/echo", body: "x", label: "put")
    ]

    results = Bench.run(steps, concurrency: 1, duration_ms: 300)

    assert %{ok: ok1, errors: 0} = step(results, "post-empty")
    assert ok1 > 0
    assert %{ok: ok2, errors: 0} = step(results, "put")
    assert ok2 > 0
  end

  defmodule OddDriver do
    @behaviour Beamdash.Bench.Driver
    @impl true
    def run(%{answer: answer} = step) do
      if step[:sleep], do: Process.sleep(step.sleep)
      answer
    end
  end

  test "a driver's odd return counts as an error or ok, never crashes the run" do
    steps = [
      %{driver: OddDriver, label: "tuple-ok", answer: {:ok, 1}},
      %{driver: OddDriver, label: "bare-atom", answer: :weird}
    ]

    results = Bench.run(steps, concurrency: 1, duration_ms: 50)

    assert %{ok: ok, errors: 0} = step(results, "tuple-ok")
    assert ok > 0
    assert %{ok: 0, errors: errors, last_error: last} = step(results, "bare-atom")
    assert errors > 0
    assert last =~ "bad_return"
  end

  test "latency percentiles reflect the time a call actually took" do
    steps = [%{driver: OddDriver, label: "sleep", answer: :ok, sleep: 10}]

    results = Bench.run(steps, concurrency: 1, duration_ms: 200)
    s = step(results, "sleep")

    # the sleep is at least 10 ms; the histogram is within 0.1% of the value
    assert s.p50_us >= 10_000 and s.p50_us < 60_000
    assert s.p99_us >= s.p50_us
    assert s.max_us >= s.p99_us
    assert s.ok > 0 and s.ok <= 20
  end

  test "a run with an owner stops once the owner is gone" do
    owner = spawn(fn -> :ok end)
    ref = Process.monitor(owner)
    assert_receive {:DOWN, ^ref, _, _, _}

    {us, results} =
      :timer.tc(fn ->
        Bench.run([Bench.rpc(node(), :erlang, :node, [])],
          concurrency: 1,
          duration_ms: 60_000,
          owner: owner
        )
      end)

    assert us < 5_000_000
    assert [%{ok: 0}] = results.steps
  end

  test "open loop paces the passes to the rate, and a late pass counts its lag" do
    steps = [%{driver: OddDriver, label: "paced", answer: :ok}]

    # 50 passes a second for half a second is about 25 calls, not the thousands
    # a closed loop makes in that time
    results = Bench.run(steps, concurrency: 1, duration_ms: 500, rate: 50)
    s = step(results, "paced")
    assert s.ok >= 15 and s.ok <= 30
    assert results.rate == 50
  end

  test "open loop charges a backlog to latency instead of dropping calls" do
    # one worker, 100 passes a second, but each call takes 30 ms: the worker
    # falls behind and each late call reports its wait as latency
    steps = [%{driver: OddDriver, label: "slow", answer: :ok, sleep: 30}]

    results = Bench.run(steps, concurrency: 1, duration_ms: 300, rate: 100)
    s = step(results, "slow")
    assert s.ok >= 5
    assert s.p99_us > 30_000
  end

  test "rate outside 1 to 10000 is refused" do
    assert_raise ArgumentError, ~r/rate must be/, fn ->
      Bench.run([Bench.rpc(node(), :erlang, :node, [])], duration_ms: 10, rate: 0)
    end
  end

  test "an HTTP step with a bare host is refused" do
    assert_raise ArgumentError, ~r/not an http/, fn -> Bench.http(:get, "http://") end
  end

  test "once the duration is up, the rest of a pass is skipped" do
    steps = [
      %{driver: OddDriver, label: "slow", answer: :ok, sleep: 60},
      Bench.rpc(node(), :erlang, :node, [], label: "after")
    ]

    results = Bench.run(steps, concurrency: 1, duration_ms: 30)

    assert %{ok: 1} = step(results, "slow")
    assert %{ok: 0, errors: 0} = step(results, "after")
  end

  @step_form %{
    "type" => "rpc",
    "label" => "",
    "concurrency" => "3",
    "duration" => "5",
    "rate" => "",
    "module" => "",
    "function" => "",
    "args" => "",
    "method" => "get",
    "url" => "",
    "body" => "",
    "expect" => "",
    "query" => "",
    "params" => "",
    "driver" => "",
    "plugin_args" => ""
  }

  # The form's steps for a plan: each map overrides the defaults of one step.
  defp plan(steps) do
    steps
    |> Enum.with_index()
    |> Map.new(fn {overrides, i} -> {Integer.to_string(i), Map.merge(@step_form, overrides)} end)
  end

  defp form_error(steps), do: elem(Bench.from_plan(plan(steps), node()), 1)

  describe "from_plan/3 (the Bench page's form)" do
    test "each step becomes a phase with its own workers, duration and rate" do
      steps = [
        %{"module" => "erlang", "function" => "statistics", "args" => ~s([":run_queue"])},
        %{
          "type" => "http",
          "label" => "health",
          "url" => "http://127.0.0.1:1/health",
          "expect" => "204",
          "concurrency" => "5",
          "duration" => "2",
          "rate" => "40"
        }
      ]

      assert {:ok, [rpc, http]} = Bench.from_plan(plan(steps), :some@node)

      assert %{concurrency: 3, duration_ms: 5000, rate: nil} = rpc

      assert %{driver: Beamdash.Bench.RPC, node: :some@node, mod: :erlang, fun: :statistics} =
               rpc.step

      assert rpc.step.args == [":run_queue"]

      assert %{label: "health", concurrency: 5, duration_ms: 2000, rate: 40} = http
      assert %{driver: Beamdash.Bench.HTTP, method: :get, expect: 204} = http.step
    end

    test "an HTTP step's URL placeholders are drawn per call" do
      steps = [
        %{"type" => "http", "method" => "get", "url" => "http://127.0.0.1:1/a/{{$int:1,9}}"}
      ]

      assert {:ok, [%{step: step}]} = Bench.from_plan(plan(steps), node())
      urls = for _ <- 1..10, do: Bench.resolve(step).url
      assert Enum.all?(urls, &String.match?(&1, ~r{^http://127\.0\.0\.1:1/a/[1-9]$}))
      assert length(Enum.uniq(urls)) > 1
    end

    test "a module named in capitals is an Elixir module" do
      assert {:ok, [%{step: %{mod: Enum, fun: :count, args: [[1]]}}]} =
               Bench.from_plan(
                 plan([%{"module" => "Enum", "function" => "count", "args" => "[[1]]"}]),
                 node()
               )
    end

    test "a body is only allowed with POST, PUT or PATCH" do
      steps = [%{"type" => "http", "url" => "http://127.0.0.1:1/", "body" => "x"}]
      assert form_error(steps) =~ ~r/^Step 1: .*needs POST/

      steps = [
        %{"type" => "http", "url" => "http://127.0.0.1:1/", "body" => "x", "method" => "post"}
      ]

      assert {:ok, [%{step: %{method: :post, body: "x"}}]} = Bench.from_plan(plan(steps), node())
    end

    test "a JSON body with generators is drawn per call" do
      steps = [
        %{
          "type" => "http",
          "url" => "http://127.0.0.1:1/",
          "method" => "post",
          "body" => ~s({"id": {"$int": [1, 9]}})
        }
      ]

      assert {:ok, [%{step: step}]} = Bench.from_plan(plan(steps), node())
      assert %{body: %{"id" => %{"$int" => [1, 9]}}} = step.template
    end

    test "an empty scenario is refused" do
      assert {:error, "Add at least one step."} = Bench.from_plan(%{}, node())
      assert {:error, "Add at least one step."} = Bench.from_plan(nil, node())
    end

    test "a scenario has at most 20 steps" do
      assert form_error(List.duplicate(%{}, 21)) == "A scenario has at most 20 steps."
    end

    test "each bad value is refused with a message that names its step" do
      assert form_error([
               %{"module" => "erlang", "function" => "node"},
               %{"module" => "erlang", "function" => "node", "concurrency" => "51"}
             ]) == "Step 2: Concurrency must be 1 to 50."

      assert form_error([%{"duration" => "1.5"}]) ==
               "Step 1: Duration (seconds) must be a whole number."

      assert form_error([%{"rate" => "0"}]) == "Step 1: Rate (passes/s) must be 1 to 10000."

      assert form_error([%{"module" => "erlang"}]) == "Step 1: Enter the RPC function."

      assert form_error([%{"module" => "erlang", "function" => "node", "args" => "{}"}]) =~
               "RPC arguments must be a JSON list"

      assert form_error([%{"type" => "http", "url" => "http://x/", "expect" => "42"}]) ==
               "Step 1: Expected status must be 100 to 599."

      assert form_error([%{"type" => "http", "url" => "ftp://x/"}]) =~ "not an http(s) URL"

      assert form_error([%{"type" => ""}]) ==
               "Step 1: Pick a step type: RPC, HTTP, SQL or a plugin driver."
    end

    test "a generator with an unknown name or bad arguments is refused" do
      assert form_error([
               %{"module" => "erlang", "function" => "node", "args" => ~s([{"$foo": 1}])}
             ]) =~
               "unknown generator $foo"

      assert form_error([
               %{"module" => "erlang", "function" => "node", "args" => ~s([{"$int": [5, 1]}])}
             ]) =~
               "the generator $int needs"
    end

    test "a rate is optional, and a bad one is refused" do
      assert {:ok, [%{rate: nil}]} =
               Bench.from_plan(plan([%{"module" => "erlang", "function" => "node"}]), node())

      assert {:ok, [%{rate: 200}]} =
               Bench.from_plan(
                 plan([%{"module" => "erlang", "function" => "node", "rate" => "200"}]),
                 node()
               )
    end
  end

  test "a typed name that is not an existing atom is refused, and no atom is made" do
    name = "NoSuchModule#{System.unique_integer([:positive])}"

    assert form_error([%{"module" => name, "function" => "node"}]) =~ "is not known here"

    assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir." <> name) end

    fun = "no_such_fun_#{System.unique_integer([:positive])}"

    assert form_error([%{"module" => "erlang", "function" => fun}]) =~ "is not known here"

    assert_raise ArgumentError, fn -> String.to_existing_atom(fun) end
  end

  describe "generators" do
    test "a string generator longer than the cap is refused" do
      assert_raise ArgumentError, ~r/needs a length/, fn ->
        Beamdash.Bench.Gen.validate!(%{"$string" => 1_000_000_000})
      end

      assert_raise ArgumentError, ~r/needs a length/, fn ->
        Beamdash.Bench.Gen.validate!(%{"$string" => [1, 1_000_000_000]})
      end

      assert %{"$string" => 10_000} = Beamdash.Bench.Gen.validate!(%{"$string" => 10_000})
    end

    alias Beamdash.Bench.Gen

    test "an integer, float, bool, uuid and string are drawn within their shape" do
      for _ <- 1..50 do
        assert n = Gen.generate(%{"$int" => [3, 7]})
        assert is_integer(n) and n in 3..7

        assert f = Gen.generate(%{"$float" => [0.5, 1.5]})
        assert is_float(f) and f >= 0.5 and f <= 1.5

        assert is_boolean(Gen.generate(%{"$bool" => true}))

        assert Gen.generate(%{"$uuid" => true}) =~
                 ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

        assert s = Gen.generate(%{"$string" => [4, 6]})
        assert byte_size(s) in 4..6 and s =~ ~r/\A[A-Za-z0-9]+\z/
      end

      assert byte_size(Gen.generate(%{"$string" => 8})) == 8
    end

    test "a choice draws one of the values, and generators nest in objects and lists" do
      assert Gen.generate(%{"$choice" => ["a", "b"]}) in ["a", "b"]

      term = %{"id" => %{"$int" => [1, 9]}, "tags" => [%{"$choice" => ["x", "y"]}], "k" => 1}
      assert %{"id" => id, "tags" => [tag], "k" => 1} = Gen.generate(term)
      assert id in 1..9 and tag in ["x", "y"]
    end

    test "each call draws again" do
      values = for _ <- 1..50, do: Gen.generate(%{"$int" => [1, 1000]})
      assert length(Enum.uniq(values)) > 1
    end

    test "a term without generators is left alone" do
      refute Gen.dynamic?(%{"a" => [1, "b"]})
      assert Gen.dynamic?(%{"a" => [%{"$bool" => true}]})
      assert Gen.generate(%{"a" => [1, "b"]}) == %{"a" => [1, "b"]}
    end

    test "unknown or badly shaped generators are refused" do
      assert_raise ArgumentError, ~r/unknown generator \$nope/, fn ->
        Beamdash.Bench.Gen.validate!(%{"$nope" => 1})
      end

      assert_raise ArgumentError, ~r/\$int needs/, fn ->
        Beamdash.Bench.Gen.validate!(%{"$int" => [9, 1]})
      end

      assert_raise ArgumentError, ~r/\$choice needs/, fn ->
        Beamdash.Bench.Gen.validate!(%{"$choice" => []})
      end
    end
  end

  test "bad input is refused before any worker starts" do
    assert_raise ArgumentError, ~r/needs POST/, fn ->
      Bench.http(:get, "http://127.0.0.1:1/", body: "x")
    end

    assert_raise ArgumentError, ~r/not an http/, fn -> Bench.http(:get, "ftp://x/") end
    assert_raise ArgumentError, ~r/at least one step/, fn -> Bench.run([], duration_ms: 10) end

    assert_raise ArgumentError, ~r/concurrency/, fn ->
      Bench.run([Bench.rpc(node(), :erlang, :node, [])], concurrency: 0, duration_ms: 10)
    end
  end

  describe "SQL steps" do
    # Nothing listens on port 1, so every call fails to connect; the run must
    # count the errors and finish, not crash.
    test "a query that cannot connect counts as errors and the run still ends" do
      steps = [
        Bench.sql("postgres://u:p@127.0.0.1:1/db", "select 1", [], label: "sql", timeout: 300)
      ]

      {{us, results}, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          :timer.tc(fn -> Bench.run(steps, concurrency: 2, duration_ms: 300) end)
        end)

      assert us < 10_000_000
      assert %{ok: 0, errors: errors, last_error: last} = step(results, "sql")
      assert errors > 0
      assert is_binary(last)
    end

    @tag :postgres
    test "a query against a real database runs, and its parameters are bound" do
      url = System.fetch_env!("BEAMDASH_PG_URL")
      steps = [Bench.sql(url, "select $1::int + 1", [41], label: "sql")]

      results = Bench.run(steps, concurrency: 2, duration_ms: 300)

      assert %{ok: ok, errors: 0} = step(results, "sql")
      assert ok > 0
    end

    test "the label is the query, never the URL with its password" do
      step = Bench.sql("postgres://user:secret@host/db", "  select 1  ")
      assert step.label == "select 1"
      refute step.label =~ "secret"
    end

    test "a URL that is not postgres, and an empty query, are refused" do
      assert_raise ArgumentError, ~r/not a postgres URL/, fn ->
        Bench.sql("mysql://x/y", "select 1")
      end

      assert_raise ArgumentError, ~r/query is empty/, fn ->
        Bench.sql("postgres://x/y", "   ")
      end
    end

    test "the form builds a SQL step, and asks for a query and a valid URL" do
      steps = [
        %{
          "type" => "sql",
          "url" => "postgres://u:p@127.0.0.1:1/db",
          "query" => "select $1",
          "params" => "[7]"
        }
      ]

      assert {:ok, [%{step: %{driver: Beamdash.Bench.SQL, query: "select $1", params: [7]}}]} =
               Bench.from_plan(plan(steps), node())

      assert form_error([%{"type" => "sql", "url" => "postgres://x/y"}]) ==
               "Step 1: Enter the SQL query."

      assert form_error([%{"type" => "sql", "url" => "http://x/", "query" => "select 1"}]) =~
               "not a postgres URL"
    end
  end

  describe "plugin drivers" do
    defmodule PluginDriver do
      @behaviour Beamdash.Bench.Driver
      @impl true
      def run(%{args: %{"fail" => true}}), do: {:error, :asked_to_fail}
      def run(_step), do: :ok
    end

    defmodule NoRunDriver do
      def other(_), do: :ok
    end

    defmodule RangeDriver do
      @behaviour Beamdash.Bench.Driver
      @impl true
      def run(%{args: %{"n" => n}}) when is_integer(n) and n in 1..10, do: :ok
      def run(_step), do: {:error, :out_of_range}
    end

    test "a chosen plugin driver becomes a phase with its JSON arguments" do
      drivers = [{"riak get", PluginDriver}]

      steps = [
        %{"type" => "plugin", "driver" => "riak get", "plugin_args" => ~s({"bucket": "b"})}
      ]

      assert {:ok,
              [%{label: "riak get", step: %{driver: PluginDriver, args: %{"bucket" => "b"}}}]} =
               Bench.from_plan(plan(steps), node(), drivers)
    end

    test "an unknown driver name, or arguments that are not an object, are refused" do
      drivers = [{"riak get", PluginDriver}]

      assert {:error, msg} =
               Bench.from_plan(plan([%{"type" => "plugin", "driver" => "nope"}]), node(), drivers)

      assert msg == ~s(Step 1: No active plugin provides the bench driver "nope".)

      assert {:error, msg} =
               Bench.from_plan(
                 plan([%{"type" => "plugin", "driver" => "riak get", "plugin_args" => "[1]"}]),
                 node(),
                 drivers
               )

      assert msg == "Step 1: Plugin driver arguments must be a JSON object, e.g. {}."
    end

    test "a driver without run/1 is refused when it is chosen" do
      assert {:error, msg} =
               Bench.from_plan(
                 plan([%{"type" => "plugin", "driver" => "riak get"}]),
                 node(),
                 [{"riak get", NoRunDriver}]
               )

      assert msg =~ "has no run/1 function"
    end

    test "a plugin driver's generated arguments are drawn per call" do
      steps = [
        %{"type" => "plugin", "driver" => "gen", "plugin_args" => ~s({"n": {"$int": [1, 10]}})}
      ]

      assert {:ok, phases} = Bench.from_plan(plan(steps), node(), [{"gen", RangeDriver}])
      results = Bench.run_plan(phases, [])
      assert [%{step: %{ok: ok, errors: 0}}] = results.phases
      assert ok > 0
    end

    test "a plugin driver runs in the engine, and its errors are counted" do
      steps = [
        %{driver: PluginDriver, label: "ok", args: %{}},
        %{driver: PluginDriver, label: "bad", args: %{"fail" => true}}
      ]

      results = Bench.run(steps, concurrency: 1, duration_ms: 100)

      assert %{ok: ok, errors: 0} = step(results, "ok")
      assert ok > 0
      assert %{ok: 0, errors: errors, last_error: last} = step(results, "bad")
      assert errors > 0
      assert last =~ "asked_to_fail"
    end
  end

  describe "run_plan/2" do
    test "phases run one after another, each with its own workers and rate" do
      rpc = Bench.rpc(node(), :erlang, :node, [], label: "node")

      results =
        Bench.run_plan(
          [
            Bench.phase(rpc, concurrency: 1, duration_ms: 100),
            Bench.phase(rpc, concurrency: 2, duration_ms: 100, rate: 50, label: "paced")
          ],
          []
        )

      assert [first, second] = results.phases
      assert %{label: "node", concurrency: 1, rate: nil, step: %{ok: ok1, errors: 0}} = first
      assert %{label: "paced", concurrency: 2, rate: 50, step: %{ok: ok2}} = second
      assert ok1 > 0 and ok2 > 0
      assert results.elapsed_ms >= first.elapsed_ms + second.elapsed_ms - 5
    end

    test "a plan stops between phases once its owner is gone" do
      owner = spawn(fn -> :ok end)
      ref = Process.monitor(owner)
      assert_receive {:DOWN, ^ref, _, _, _}

      rpc = Bench.rpc(node(), :erlang, :node, [])
      assert %{phases: []} = Bench.run_plan([Bench.phase(rpc, duration_ms: 60_000)], owner: owner)
    end

    test "an empty plan is refused" do
      assert_raise ArgumentError, ~r/at least one step/, fn -> Bench.run_plan([], []) end
    end
  end

  describe "inputs drawn on every call" do
    # the values of one call's step, drawn now
    defp drawn(step), do: Bench.resolve(step)

    test "RPC args are drawn again on each call" do
      step = Bench.rpc(node(), :erlang, :element, [%{"$int" => [1, 1_000_000]}])
      values = for _ <- 1..5, do: hd(drawn(step).args)
      assert length(Enum.uniq(values)) > 1
    end

    test "SQL params are drawn again on each call" do
      step = Bench.sql("postgres://u:p@localhost/db", "select $1", [%{"$uuid" => true}])
      values = for _ <- 1..5, do: hd(drawn(step).params)
      assert length(Enum.uniq(values)) == 5
    end

    test "a placeholder in the URL is drawn again, and URI-encoded" do
      step = Bench.http(:get, "http://127.0.0.1:1/items/{{$int:1,9}}/{{$choice:a/b?c}}")
      urls = for _ <- 1..20, do: drawn(step).url

      assert Enum.all?(
               urls,
               &String.match?(&1, ~r{^http://127\.0\.0\.1:1/items/[1-9]/a%2Fb%3Fc$})
             )

      assert length(Enum.uniq(urls)) > 1
    end

    test "the driver refuses a URL whose scheme is not http(s)" do
      step = %{
        method: :get,
        url: "ftp://127.0.0.1:1/x",
        headers: [],
        body: nil,
        timeout: 100,
        expect: 200..299
      }

      assert {:error, :not_http_url} = Beamdash.Bench.HTTP.run(step)
    end

    test "a URL without placeholders is sent as it is" do
      step = Bench.http(:get, "http://127.0.0.1:1/plain")
      assert drawn(step).url == "http://127.0.0.1:1/plain"
    end

    test "a bad placeholder in the URL is refused before anything runs" do
      assert_raise ArgumentError, ~r/the placeholder \{\{\$int:9,1\}\}/, fn ->
        Bench.http(:get, "http://127.0.0.1:1/{{$int:9,1}}")
      end

      assert_raise ArgumentError, ~r/must start with a generator name/, fn ->
        Bench.http(:get, "http://127.0.0.1:1/{{int:1,9}}")
      end
    end

    test "a typo in a placeholder is refused, not sent as text" do
      # unclosed, a stray closing brace, and an empty choice
      for url <- [
            "http://127.0.0.1:1/{{$int:1,9",
            "http://127.0.0.1:1/x}}",
            "http://127.0.0.1:1/{{$choice:{a}}}",
            "http://127.0.0.1:1/{{$choice:}}"
          ] do
        assert_raise ArgumentError, fn -> Bench.http(:get, url) end
      end
    end
  end
end
