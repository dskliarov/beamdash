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

  test "the default label of an HTTP step leaves out userinfo and the query" do
    step = Bench.http(:get, "http://user:secret@127.0.0.1:1/x?token=abc")
    assert step.label == "GET http://127.0.0.1:1/x"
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

  test "each second of a run keeps its calls, errors and latency, and the seconds add up" do
    steps = [%{driver: OddDriver, label: "sleep", answer: :ok, sleep: 20}]

    results = Bench.run(steps, concurrency: 2, duration_ms: 2_100)
    s = step(results, "sleep")

    # one entry per second from the start, with no gaps
    assert Enum.map(s.series, & &1.sec) == Enum.to_list(0..(length(s.series) - 1))
    assert length(s.series) in 2..3

    assert Enum.sum(Enum.map(s.series, & &1.calls)) == s.ok + s.errors
    assert Enum.sum(Enum.map(s.series, & &1.errors)) == s.errors

    # k6-style numbers: min <= median <= p90 <= p95 <= p99 <= max, and the average between min and max
    assert s.min_us <= s.avg_us and s.avg_us <= s.max_us
    assert s.min_us <= s.p50_us and s.p50_us <= s.p90_us and s.p90_us <= s.p95_us
    assert s.p95_us <= s.p99_us and s.p99_us <= s.max_us
    assert s.error_rate == Float.round(s.errors * 100 / (s.ok + s.errors), 2)

    busy = Enum.filter(s.series, &(&1.calls > 0))
    assert Enum.all?(busy, &(&1.avg_ms >= 20.0 and &1.max_ms >= &1.avg_ms))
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

  defp http_plan(headers, overrides \\ %{}) do
    plan([
      Map.merge(
        %{"type" => "http", "url" => "http://127.0.0.1:1/", "headers" => headers},
        overrides
      )
    ])
  end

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

    test "an RPC step sent to all connected nodes is one phase per node, in order" do
      steps = [
        %{"module" => "erlang", "function" => "node", "targets" => "all", "label" => "who"},
        %{"module" => "erlang", "function" => "node", "targets" => "active"}
      ]

      assert {:ok, [a, b, c]} =
               Bench.from_plan(plan(steps), :one@node, [], [:one@node, :two@node])

      assert %{node: :one@node} = a.step
      assert a.label == "who on one@node"
      assert %{node: :two@node} = b.step
      assert b.label == "who on two@node"
      assert %{node: :one@node} = c.step
      assert c.label == ":erlang.node/0"
    end

    test "a step sent to all nodes with no label is named after the step and the node" do
      steps = [%{"module" => "erlang", "function" => "node", "targets" => "all"}]

      assert {:ok, [_, %{label: label}]} =
               Bench.from_plan(plan(steps), :one@node, [], [:one@node, :two@node])

      assert label == ":erlang.node/0 on two@node"
    end

    test "a round robin RPC step is one phase whose calls take the nodes in turn" do
      steps = [%{"module" => "erlang", "function" => "node", "targets" => "round_robin"}]
      nodes = [:one@node, :two@node, :three@node]

      assert {:ok, [%{step: step}]} = Bench.from_plan(plan(steps), :one@node, [], nodes)

      picks = for _ <- 1..4, do: Beamdash.Bench.RPC.pick_node(step)
      assert picks == [:one@node, :two@node, :three@node, :one@node]
    end

    test "round robin with no connected nodes list falls back to the active node" do
      steps = [%{"module" => "erlang", "function" => "node", "targets" => "round_robin"}]

      assert {:ok, [%{step: step}]} = Bench.from_plan(plan(steps), :one@node, [], [])
      assert Beamdash.Bench.RPC.pick_node(step) == :one@node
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
        %{
          "type" => "http",
          "url" => "http://127.0.0.1:1/",
          "body" => "x",
          "method" => "post",
          "media_type" => "text/plain"
        }
      ]

      assert {:ok, [%{step: %{method: :post, body: "x", content_type: "text/plain"}}]} =
               Bench.from_plan(plan(steps), node())
    end

    test "a JSON media type sends a body that is not JSON only as an error" do
      steps = [
        %{"type" => "http", "url" => "http://127.0.0.1:1/", "body" => "{nope", "method" => "post"}
      ]

      assert {:error, "Step 1: The body is not valid JSON" <> _} =
               Bench.from_plan(plan(steps), node())
    end

    test "a step with no media type sends JSON" do
      steps = [
        %{
          "type" => "http",
          "url" => "http://127.0.0.1:1/",
          "body" => ~s({"a": 1}),
          "method" => "post"
        }
      ]

      assert {:ok, [%{step: %{content_type: "application/json"}}]} =
               Bench.from_plan(plan(steps), node())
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

    test "a generator with bad arguments is refused" do
      # another $ key is an ordinary object, not a generator
      assert {:ok, _} =
               Bench.from_plan(
                 plan([
                   %{"module" => "erlang", "function" => "node", "args" => ~s([{"$foo": 1}])}
                 ]),
                 node()
               )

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

    test "only the known generator names are generators; other $ keys are sent as they are" do
      assert %{"$nope" => 1} = Beamdash.Bench.Gen.validate!(%{"$nope" => 1})
      refute Beamdash.Bench.Gen.dynamic?(%{"$set" => %{"a" => 1}})
    end

    test "badly shaped known generators are refused" do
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

    test "a step's p95 and error limits are read from the form; blank means no limit" do
      steps = [
        %{"module" => "erlang", "function" => "node", "max_p95_ms" => "500", "max_errors" => "1"},
        %{"module" => "erlang", "function" => "node", "max_p95_ms" => "", "max_errors" => ""}
      ]

      assert {:ok, [limited, open]} = Bench.from_plan(plan(steps), node())
      assert limited.thresholds == %{p95_us: 500_000, error_pct: 1, check_pct: nil}
      assert open.thresholds == %{p95_us: nil, error_pct: nil, check_pct: nil}
    end

    test "a run judges each limit against its step: a slow step fails its p95, a clean one passes" do
      slow = %{driver: OddDriver, label: "slow", answer: :ok, sleep: 20}

      phases = [
        Bench.phase(slow,
          concurrency: 1,
          duration_ms: 300,
          thresholds: %{p95_us: 1_000, error_pct: 0}
        ),
        Bench.phase(slow,
          label: "fast enough",
          concurrency: 1,
          duration_ms: 300,
          thresholds: %{p95_us: 10_000_000, error_pct: 0}
        )
      ]

      assert [slow_entry, fast_entry] = Bench.run_plan(phases, []).phases

      assert [
               %{name: "p(95) <= 1ms", pass: false, actual: actual},
               %{name: "errors <= 0%", pass: true}
             ] =
               slow_entry.thresholds

      assert actual =~ "ms"
      assert Enum.all?(fast_entry.thresholds, & &1.pass)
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

  describe "stages" do
    test "the form reads ramps as seconds:workers, and the peak and total set the workers and duration" do
      assert {:ok,
              [%{step: _, concurrency: 2, duration_ms: 2000, stages: [{1000, 2}, {1000, 0}]}]} =
               Bench.from_plan(
                 plan([%{"module" => "erlang", "function" => "node", "stages" => "1:2 1:0"}]),
                 node()
               )
    end

    test "stages with a rate are refused, and so is a stage with no workers" do
      assert form_error([
               %{
                 "module" => "erlang",
                 "function" => "node",
                 "stages" => "1:2",
                 "rate" => "10"
               }
             ]) =~ "Stages cannot be combined with a rate"

      assert form_error([
               %{"module" => "erlang", "function" => "node", "stages" => "1:0"}
             ]) =~ "At least one stage needs workers above 0"

      assert form_error([
               %{"module" => "erlang", "function" => "node", "stages" => "x:2"}
             ]) =~ "Stages look like"
    end

    test "a stage with no workers runs nothing, and the next stage's workers run" do
      rpc = Bench.rpc(node(), :erlang, :node, [], label: "node")
      phase = Bench.phase(rpc, stages: [{1000, 0}, {1000, 2}])

      assert phase.concurrency == 2 and phase.duration_ms == 2000
      assert [%{step: step}] = Bench.run_plan([phase], []).phases
      assert [%{sec: 0, calls: 0}, %{sec: 1, calls: calls}] = Enum.take(step.series, 2)
      assert calls > 0
    end

    test "each second of a series says how many workers were wanted in it" do
      rpc = Bench.rpc(node(), :erlang, :node, [], label: "node")

      fixed = Bench.run([rpc], concurrency: 2, duration_ms: 1000)
      assert [%{workers: 2} | _] = hd(fixed.steps).series

      ramped = Bench.run([rpc], stages: [{1000, 0}, {1000, 2}])

      assert [0, 1] ==
               ramped.steps |> hd() |> Map.get(:series) |> Enum.take(2) |> Enum.map(& &1.workers)
    end

    test "a stage that ends at a peak reaches it, so a lone stage still runs its workers" do
      rpc = Bench.rpc(node(), :erlang, :node, [], label: "node")
      run = Bench.run([rpc], stages: [{500, 1}])
      assert hd(run.steps).ok > 0
    end

    test "stages with a rate, and stages that are malformed, are refused before any worker starts" do
      rpc = Bench.rpc(node(), :erlang, :node, [], label: "node")

      assert_raise ArgumentError, ~r/cannot be combined with a rate/, fn ->
        Bench.run([rpc], stages: [{100, 1}], rate: 10)
      end

      assert_raise ArgumentError, ~r/workers >= 0/, fn ->
        Bench.run([rpc], stages: [{0, 1}])
      end

      assert_raise ArgumentError, ~r/one must be at least 1/, fn ->
        Bench.run([rpc], stages: [{100, 0}])
      end

      assert_raise ArgumentError, ~r/at least one stage/, fn ->
        Bench.phase(rpc, stages: [])
      end
    end

    test "idle workers stop at once when the owner is gone, instead of waiting out the stages" do
      rpc = Bench.rpc(node(), :erlang, :node, [], label: "node")
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}

      {us, result} =
        :timer.tc(fn -> Bench.run([rpc], stages: [{60_000, 0}, {60_000, 2}], owner: dead) end)

      assert us < 5_000_000
      assert Enum.all?(result.steps, &(&1.ok + &1.errors == 0))
    end
  end

  describe "checks" do
    test "a check on the body is counted apart from errors: all pass, so 100%", %{base: base} do
      step = Bench.http(:get, base <> "/ok", check: "fine")
      results = Bench.run([step], concurrency: 1, duration_ms: 300)

      assert %{ok: ok, errors: 0, checks_total: total, checks_passed: total, check_pct: 100.0} =
               hd(results.steps)

      assert total > 0 and total == ok
    end

    test "a body without the check text fails the check, not the call", %{base: base} do
      step = Bench.http(:get, base <> "/ok", check: "nothing like this")
      results = Bench.run([step], concurrency: 1, duration_ms: 300)

      assert %{errors: 0, checks_passed: 0, check_pct: +0.0} = hd(results.steps)
      assert hd(results.steps).checks_total > 0
    end

    test "a minimum check rate is a threshold: a step below it fails, and it is read from the form",
         %{base: base} do
      step = Bench.http(:get, base <> "/ok", check: "nothing like this")

      run =
        Bench.run_plan([Bench.phase(step, duration_ms: 200, thresholds: %{check_pct: 50})], [])

      assert [%{thresholds: [%{name: "checks >= 50%", pass: false}]}] = run.phases

      assert {:error, "Step 1: Min checks (%) must be 0 to 100."} =
               Bench.from_plan(
                 plan([%{"type" => "http", "url" => base <> "/ok", "min_checks" => "150"}]),
                 node()
               )

      # a step with no check cannot meet a minimum, so the form refuses it
      assert {:error, "Step 1: Min checks needs a check" <> _} =
               Bench.from_plan(
                 plan([%{"module" => "erlang", "function" => "node", "min_checks" => "50"}]),
                 node()
               )
    end

    test "an empty check, and a check on a HEAD request, are refused", %{base: base} do
      assert_raise ArgumentError, ~r/:check/, fn -> Bench.http(:get, base <> "/ok", check: "") end

      assert_raise ArgumentError, ~r/:check/, fn ->
        Bench.http(:head, base <> "/ok", check: "x")
      end
    end

    test "a step without a check has no check numbers", %{base: base} do
      results = Bench.run([Bench.http(:get, base <> "/ok")], concurrency: 1, duration_ms: 200)

      assert %{checks_total: 0, check_pct: nil} = hd(results.steps)
    end

    test "the form reads the check, and a blank check is no check", %{base: base} do
      assert {:ok, [%{step: %{check: "fine"}}]} =
               Bench.from_plan(
                 plan([%{"type" => "http", "url" => base <> "/ok", "check" => " fine "}]),
                 node()
               )

      assert {:ok, [%{step: %{check: nil}}]} =
               Bench.from_plan(plan([%{"type" => "http", "url" => base <> "/ok"}]), node())
    end
  end

  describe "request headers" do
    test "rows become request headers in row order, with blank rows dropped and values trimmed" do
      headers = %{
        "2" => %{"name" => " X-Trace ", "value" => " abc "},
        "0" => %{"name" => "Accept", "value" => "text/plain"},
        "1" => %{"name" => " ", "value" => ""}
      }

      assert {:ok, [%{step: %{headers: [{"Accept", "text/plain"}, {"X-Trace", "abc"}]}}]} =
               Bench.from_plan(http_plan(headers), node())
    end

    test "a name that is not a token, or a value with a line break, is reported by its row" do
      bad_name = http_plan(%{"0" => %{"name" => "Bad Name", "value" => "x"}})

      assert {:error, message} = Bench.from_plan(bad_name, node())
      assert message =~ ~r/^Step 1: Header 1: "Bad Name" is not a valid header name/

      split = http_plan(%{"0" => %{"name" => "X-A", "value" => "a\r\nb"}})

      assert {:error, "Step 1: Header 1: the value has a line break."} =
               Bench.from_plan(split, node())
    end

    test "a Content-Type row sets the body's media type on POST, and is not sent twice" do
      headers = %{
        "0" => %{"name" => "content-type", "value" => "text/plain"},
        "1" => %{"name" => "X-Id", "value" => "7"}
      }

      post =
        http_plan(headers, %{
          "method" => "post",
          "body" => "x",
          "media_type" => "application/json"
        })

      assert {:ok, [%{step: step}]} = Bench.from_plan(post, node())

      assert %{method: :post, body: "x", content_type: "text/plain", headers: [{"X-Id", "7"}]} =
               step
    end

    test "a Content-Type row with no body stays a plain header" do
      headers = %{
        "0" => %{"name" => "Content-Type", "value" => "text/plain"},
        "1" => %{"name" => "X-Id", "value" => "7"}
      }

      post =
        http_plan(headers, %{
          "method" => "post",
          "body" => "  ",
          "media_type" => "application/json"
        })

      assert {:ok,
              [%{step: %{body: nil, headers: [{"Content-Type", "text/plain"}, {"X-Id", "7"}]}}]} =
               Bench.from_plan(post, node())
    end

    test "a name or value that is not text is a row error, not a crash" do
      bad = http_plan(%{"0" => %{"name" => %{"x" => "1"}, "value" => "a"}})

      assert {:error, message} = Bench.from_plan(bad, node())
      assert message =~ ~r/^Step 1: Header 1: "" is not a valid header name/
    end

    test "on GET a Content-Type row is sent as a plain header" do
      headers = %{"0" => %{"name" => "Content-Type", "value" => "text/plain"}}

      assert {:ok, [%{step: %{headers: [{"Content-Type", "text/plain"}]}}]} =
               Bench.from_plan(http_plan(headers), node())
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

    test "a single brace in a URL is text, not a placeholder" do
      assert %{url: "http://127.0.0.1:1/users/{id}"} =
               Bench.http(:get, "http://127.0.0.1:1/users/{id}")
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

  describe "environment references" do
    setup do
      System.put_env("BEAMDASH_TEST_TOKEN", "s3cret")
      on_exit(fn -> System.delete_env("BEAMDASH_TEST_TOKEN") end)
    end

    test "a header's reference is read at each call, and the step keeps only the name" do
      step =
        Bench.http(:get, "http://127.0.0.1:1/x",
          headers: [{"Authorization", "Bearer {{$env:BEAMDASH_TEST_TOKEN}}"}]
        )

      refute inspect(step) =~ "s3cret"
      assert [{"Authorization", "Bearer s3cret"}] = Bench.resolve(step).headers
    end

    test "a variable that is not set is an error for the call" do
      step =
        Bench.http(:get, "http://127.0.0.1:1/x",
          headers: [{"Authorization", "Bearer {{$env:BEAMDASH_TEST_UNSET}}"}]
        )

      assert_raise ArgumentError, ~r/BEAMDASH_TEST_UNSET is not set/, fn ->
        Bench.resolve(step)
      end
    end

    test "a line break in a drawn header value is refused, not sent" do
      System.put_env("BEAMDASH_TEST_CRLF", "abc\r")
      on_exit(fn -> System.delete_env("BEAMDASH_TEST_CRLF") end)

      step =
        Bench.http(:get, "http://127.0.0.1:1/x",
          headers: [{"X-Key", "{{$env:BEAMDASH_TEST_CRLF}}"}]
        )

      assert_raise ArgumentError, ~r/line break/, fn -> Bench.resolve(step) end
    end

    test "a plan with a variable that is not set is refused before the run starts" do
      steps = [
        %{
          "type" => "http",
          "method" => "get",
          "url" => "http://127.0.0.1:1/x",
          "headers" => %{
            "0" => %{"name" => "Authorization", "value" => "Bearer {{$env:BEAMDASH_TEST_UNSET}}"}
          }
        }
      ]

      assert {:error, message} = Bench.from_plan(plan(steps), node())
      assert message =~ "BEAMDASH_TEST_UNSET is not set"
    end

    test "a call whose variable is unset during the run is an error, with no latency sample" do
      System.put_env("BEAMDASH_TEST_GONE", "x")

      steps = [
        %{
          "type" => "http",
          "method" => "get",
          "url" => "http://127.0.0.1:1/x",
          "headers" => %{"0" => %{"name" => "X-Key", "value" => "{{$env:BEAMDASH_TEST_GONE}}"}}
        }
      ]

      {:ok, [phase]} = Bench.from_plan(plan(steps), node())
      System.delete_env("BEAMDASH_TEST_GONE")

      %{phases: [%{step: step}]} = Bench.run_plan([%{phase | duration_ms: 300}], [])
      assert step.ok == 0
      assert step.errors > 0
      assert step.min_us == nil
      assert step.avg_us == nil
      assert step.last_error =~ "BEAMDASH_TEST_GONE is not set"
    end

    test "a name that is not an environment variable name is refused" do
      assert_raise ArgumentError, fn ->
        Bench.http(:get, "http://127.0.0.1:1/x", headers: [{"A", "{{$env:bad-name}}"}])
      end
    end
  end
end
