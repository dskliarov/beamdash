defmodule Beamdash.BenchLiveTest do
  # The Bench tab's callbacks, called directly on a socket as the other page
  # tests do. The RPC step runs on this VM's own node, so no peer is needed.
  use ExUnit.Case, async: false

  alias Beamdash.Test.Fixture
  alias BeamdashWeb.BenchLive
  alias Phoenix.LiveView.{Lifecycle, Socket}

  defp socket(conn) do
    socket =
      Fixture.with_conn(%Socket{
        transport_pid: self(),
        private: %{lifecycle: %Lifecycle{}, live_temp: %{}}
      })

    # as the Console page nests it: the server comes from the session
    {:ok, socket} = BenchLive.mount(%{}, %{"server" => conn.server}, socket)
    Phoenix.Component.assign(socket, status: conn.status, node: conn.node)
  end

  # the same keys as Beamdash.Test.Fixture.with_conn/1, so the header can render
  defp stored_scenarios, do: Beamdash.Store.query(:bench_scenarios, limit: 1_000)

  defp connected,
    do: %{
      server: Beamdash.Target,
      status: :connected,
      node: node(),
      node_input: "",
      error: nil,
      info: nil,
      selected_node: nil,
      kube_clusters: []
    }

  @step %{
    "type" => "rpc",
    "label" => "",
    "concurrency" => "2",
    "duration" => "1",
    "rate" => "",
    "module" => "erlang",
    "function" => "node",
    "args" => "[]",
    "method" => "get",
    "url" => "",
    "body" => "",
    "expect" => "",
    "query" => "",
    "params" => "",
    "driver" => "",
    "plugin_args" => ""
  }

  # The form's params for a scenario of the given steps (each a map of overrides).
  defp open_run(socket, id) do
    {:noreply, socket} = BenchLive.handle_event("show_run", %{"id" => id}, socket)
    socket
  end

  defp close_run(socket) do
    {:noreply, socket} = BenchLive.handle_event("close_run", %{}, socket)
    socket
  end

  defp plan_params(steps \\ [%{}]) do
    %{
      "steps" =>
        steps
        |> Enum.with_index()
        |> Map.new(fn {overrides, i} -> {Integer.to_string(i), Map.merge(@step, overrides)} end)
    }
  end

  test "a scenario is refused while the connection is not up" do
    socket = socket(%{connected() | status: :disconnected, node: nil})

    assert {:noreply, socket} = BenchLive.handle_event("run", plan_params(), socket)
    assert socket.assigns.error == "Connect to a node first."
    refute socket.assigns.running
  end

  test "a form with a bad value is refused with a message, and nothing runs" do
    socket = socket(connected())

    assert {:noreply, socket} =
             BenchLive.handle_event("run", plan_params([%{"concurrency" => "0"}]), socket)

    assert socket.assigns.error == "Step 1: Concurrency must be 1 to 50."
    refute socket.assigns.running
    refute_received {:beamdash_bench_done, _, _}
  end

  test "a run reports its results once, and a second Run while it is busy is ignored" do
    socket = socket(connected())

    assert {:noreply, socket} = BenchLive.handle_event("run", plan_params(), socket)
    assert socket.assigns.running
    ref = socket.assigns.run_ref

    # Run again while busy: nothing new starts
    assert {:noreply, same} = BenchLive.handle_event("run", plan_params(), socket)
    assert same.assigns.run_ref == ref
    refute_received {:beamdash_bench_done, _, _}

    assert_receive {:beamdash_bench_done, ^ref, outcome}, 5_000
    assert {:noreply, done} = BenchLive.handle_info({:beamdash_bench_done, ref, outcome}, socket)

    refute done.assigns.running
    assert {:ok, result} = outcome

    assert [%{concurrency: 2, step: %{label: ":erlang.node/0", ok: ok, errors: 0}}] =
             result.phases

    assert ok > 0
    assert done.assigns.result == result
  end

  test "a run whose process dies without a result clears Run and shows why" do
    socket = socket(connected())
    {:noreply, socket} = BenchLive.handle_event("run", plan_params(), socket)
    mon = socket.assigns.run_mon
    ref = socket.assigns.run_ref

    down = {:DOWN, mon, :process, self(), :killed}
    assert {:noreply, done} = BenchLive.handle_info(down, socket)

    refute done.assigns.running
    assert done.assigns.error =~ "The run stopped"
    assert done.assigns.run_ref == nil
    # the run's own result, if it arrives late, is ignored
    assert {:noreply, same} =
             BenchLive.handle_info({:beamdash_bench_done, ref, {:ok, %{}}}, done)

    assert same.assigns.result == nil
  end

  test "a result for an earlier run is ignored" do
    socket = socket(connected())
    {:noreply, socket} = BenchLive.handle_event("run", plan_params(), socket)
    assert_receive {:beamdash_bench_done, _ref, _}, 5_000

    stale = {:beamdash_bench_done, make_ref(), {:ok, %{phases: [], elapsed_ms: 0}}}
    assert {:noreply, same} = BenchLive.handle_info(stale, socket)
    assert same.assigns.result == nil
  end

  describe "the step list" do
    test "a step is added and removed, with the typed values kept" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event("change", plan_params([%{"label" => "first"}]), socket)

      {:noreply, socket} = BenchLive.handle_event("add_step", %{}, socket)
      assert length(socket.assigns.steps) == 2
      assert hd(socket.assigns.steps)["label"] == "first"

      {:noreply, socket} = BenchLive.handle_event("remove_step", %{"index" => "0"}, socket)
      assert [%{"type" => "rpc"}] = socket.assigns.steps
    end

    test "a crafted field of the wrong type is dropped, not kept" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          %{"steps" => %{"0" => %{"type" => "rpc", "stages" => %{"x" => "1"}, "label" => "ok"}}},
          socket
        )

      assert %{"stages" => "", "label" => "ok"} = hd(socket.assigns.steps)
    end

    test "a change keeps the fields the form did not send, and a GET clears the body it hides" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          %{
            "steps" => %{
              "0" => %{
                "type" => "http",
                "method" => "post",
                "url" => "http://x/",
                "body" => ~s({"a":1})
              }
            }
          },
          socket
        )

      # a GET does not show the body, and the form does not send the url or the body
      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          %{"steps" => %{"0" => %{"type" => "http", "method" => "get"}}},
          socket
        )

      assert %{"method" => "get", "url" => "http://x/", "body" => ""} = hd(socket.assigns.steps)
    end

    test "the last step cannot be removed, and there is a limit on steps" do
      socket = socket(connected())

      {:noreply, same} = BenchLive.handle_event("remove_step", %{"index" => "0"}, socket)
      assert length(same.assigns.steps) == 1

      socket =
        Enum.reduce(1..25, socket, fn _, s ->
          {:noreply, s} = BenchLive.handle_event("add_step", %{}, s)
          s
        end)

      assert length(socket.assigns.steps) == 20
      assert socket.assigns.error == "A scenario has at most 20 steps."
    end

    test "a change ignores entries that are not steps, and shows at most 20" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          %{"steps" => %{"0" => "x", "1" => %{"label" => "kept"}}},
          socket
        )

      assert [%{"label" => "kept"}] = socket.assigns.steps

      many = Map.new(0..29, fn i -> {Integer.to_string(i), %{"label" => "s#{i}"}} end)
      {:noreply, socket} = BenchLive.handle_event("change", %{"steps" => many}, socket)
      assert length(socket.assigns.steps) == 20
    end

    test "a change keeps the steps in the order the form sends them" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([%{"label" => "a"}, %{"label" => "b", "type" => "http"}]),
          socket
        )

      assert [%{"label" => "a"}, %{"label" => "b", "type" => "http"}] = socket.assigns.steps
    end
  end

  test "a two-step scenario runs both steps in order and reports each" do
    socket = socket(connected())

    params =
      plan_params([
        %{"label" => "first", "concurrency" => "1", "duration" => "1"},
        %{"label" => "second", "concurrency" => "2", "duration" => "1", "rate" => "50"}
      ])

    assert {:noreply, socket} = BenchLive.handle_event("run", params, socket)
    ref = socket.assigns.run_ref
    assert_receive {:beamdash_bench_done, ^ref, outcome}, 10_000
    assert {:noreply, done} = BenchLive.handle_info({:beamdash_bench_done, ref, outcome}, socket)

    assert {:ok, %{phases: [first, second]}} = outcome
    assert %{label: "first", concurrency: 1, rate: nil} = first
    assert %{label: "second", concurrency: 2, rate: 50} = second
    assert done.assigns.result.phases == [first, second]
  end

  describe "the rendered page" do
    # the layout's header needs the syntax the on_mount hooks would have set
    defp html(socket) do
      socket.assigns
      |> Map.put_new(:syntax, :erlang)
      |> BenchLive.render()
      |> Phoenix.LiveViewTest.rendered_to_string()
    end

    test "each step shows its type's fields, and the step's own concurrency, duration and rate" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([
            %{"type" => "rpc"},
            %{"type" => "http", "method" => "post", "url" => "http://x/y"},
            %{"type" => "sql", "url" => "postgres://u@h/db"},
            %{"type" => "plugin"}
          ]),
          socket
        )

      page = html(socket)

      assert page =~ ~s(id="bench-form")
      # step 1 is the open one: its own fields only
      assert page =~ ~s(name="steps[0][type]")
      assert page =~ ~s(name="steps[0][module]")
      refute page =~ ~s(name="steps[0][url]")
      # the other steps show as text; their values still travel with the form
      refute page =~ ~s(<select name="steps[1][method]")
      assert page =~ ~s(type="hidden" name="steps[1][method]")
      assert page =~ "HTTP POST http://x/y"
      assert page =~ "PostgreSQL no query"
      assert page =~ "Plugin driver none picked"
      assert page =~ ~s(id="bench-step-3")
      assert page =~ ~s(id="bench-run")
      assert page =~ "Run scenario"

      # opening the plugin step shows its driver field, and says that none is loaded
      {:noreply, socket} = BenchLive.handle_event("edit_step", %{"index" => "3"}, socket)
      page = html(socket)
      refute page =~ "Plugin driver none picked"
      assert page =~ "No active plugin provides a bench driver"
    end

    test "only the open step shows its fields; the others show as text with an Edit button" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([
            %{"type" => "rpc"},
            %{"type" => "http", "method" => "get", "url" => "http://a"}
          ]),
          socket
        )

      assert socket.assigns.editing == 0
      page = html(socket)
      assert page =~ ~s(name="steps[0][module]")
      refute page =~ ~s(type="url" name="steps[1][url]")
      assert page =~ ~s(aria-label="Edit step 2")

      {:noreply, socket} = BenchLive.handle_event("edit_step", %{"index" => "1"}, socket)
      assert socket.assigns.editing == 1
      page = html(socket)
      assert page =~ ~s(type="url" name="steps[1][url]")
      refute page =~ ~s(type="text" name="steps[0][module]")
      assert page =~ ~s(aria-label="Edit step 1")
    end

    test "a step that is not in the list cannot be opened" do
      socket = socket(connected())
      {:noreply, same} = BenchLive.handle_event("edit_step", %{"index" => "5"}, socket)
      assert same.assigns.editing == 0
    end

    test "adding a step opens it; removing the open step opens the step that takes its place" do
      socket = socket(connected())
      {:noreply, socket} = BenchLive.handle_event("add_step", %{}, socket)
      {:noreply, socket} = BenchLive.handle_event("add_step", %{}, socket)
      assert socket.assigns.editing == 2

      {:noreply, socket} = BenchLive.handle_event("edit_step", %{"index" => "0"}, socket)
      {:noreply, socket} = BenchLive.handle_event("remove_step", %{"index" => "0"}, socket)
      assert socket.assigns.editing == 0
      assert length(socket.assigns.steps) == 2

      {:noreply, socket} = BenchLive.handle_event("edit_step", %{"index" => "1"}, socket)
      {:noreply, socket} = BenchLive.handle_event("remove_step", %{"index" => "0"}, socket)
      assert socket.assigns.editing == 0
    end

    test "the Configure tab holds the form, and the Help tab holds the usage" do
      socket = socket(connected())

      page = html(socket)
      assert page =~ ~s(id="bench-form")
      refute page =~ ~s(id="bench-help")
      assert page =~ ~s(aria-selected="true")

      {:noreply, socket} = BenchLive.handle_event("tab", %{"view" => "help"}, socket)
      page = html(socket)
      refute page =~ ~s(id="bench-form")
      assert page =~ ~s(id="bench-help")
      assert page =~ "How to run a scenario"
      assert page =~ "Concurrency, duration and rate"
      # the help's examples print as written, not as HEEx expressions
      assert page =~ ~s({{$int:1,9}})
      assert page =~ ~s({"$int": [1, 100]})

      {:noreply, back} = BenchLive.handle_event("tab", %{"view" => "configure"}, socket)
      assert html(back) =~ ~s(id="bench-form")
    end

    test "a tab name the page does not know is ignored" do
      socket = socket(connected())
      assert {:noreply, same} = BenchLive.handle_event("tab", %{"view" => "nope"}, socket)
      assert same.assigns.tab == :configure
    end

    test "the results table appears once a run has a result" do
      socket = socket(connected())
      refute html(socket) =~ ~s(id="bench-results")

      {:noreply, socket} = BenchLive.handle_event("run", plan_params(), socket)
      ref = socket.assigns.run_ref
      assert_receive {:beamdash_bench_done, ^ref, outcome}, 5_000
      {:noreply, done} = BenchLive.handle_info({:beamdash_bench_done, ref, outcome}, socket)

      assert html(done) =~ ~s(id="bench-results")
    end
  end

  describe "RPC module and function suggestions" do
    @modules [
      {:lists, [seq: 2, map: 2], [helper: 0]},
      {Enum, [count: 1], []},
      # an Erlang module with a capital: the form would read it as an Elixir module
      {:Foo, [bar: 0], []},
      {:"Elixir.foo", [baz: 0], []}
    ]

    defp with_modules(socket), do: Phoenix.Component.assign(socket, modules: @modules)

    defp rpc_step(socket, overrides) do
      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([Map.merge(%{"type" => "rpc"}, overrides)]),
          socket
        )

      socket
    end

    test "a local function is not listed: an RPC call reaches exports only" do
      page = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "lists"}) |> html()

      assert page =~ ~s(<input type="text" name="steps[0][function]")
      assert page =~ ~s(id="bench-function-0")
      assert page =~ ~s(&quot;map&quot;)
      refute page =~ ~s(&quot;helper&quot;)
    end

    test "the module dropdown lists the loaded modules by their form names" do
      page = socket(connected()) |> with_modules() |> rpc_step(%{}) |> html()

      assert page =~ ~s(<input type="text" name="steps[0][module]")
      assert page =~ ~s(id="bench-module-0")
      assert page =~ ~s(&quot;lists&quot;)
      # an Elixir module is written without its prefix
      assert page =~ ~s(&quot;Enum&quot;)
      refute page =~ ~s(&quot;Elixir.Enum&quot;)
      # an Erlang module with a capital, or named Elixir.foo, would not read back the same
      refute page =~ ~s(&quot;Foo&quot;)
      refute page =~ ~s(&quot;Elixir.foo&quot;)
      refute page =~ ~s(&quot;foo&quot;)
    end

    test "a module the node has not loaded is kept as typed, and its functions are not offered" do
      page = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "nope"}) |> html()

      assert page =~ ~s(value="nope")
      assert page =~ ~s(placeholder="Type a function name")
      refute page =~ ~s(&quot;helper&quot;)
    end

    test "an Erlang module with a capital that is not loaded is not offered as an option" do
      page = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "Fo"}) |> html()

      refute page =~ ~s(&quot;Foo&quot;)
      assert page =~ ~s(value="Fo")
    end

    test "once the module is loaded, its functions are listed as dropdown options" do
      page = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "lists"}) |> html()

      assert page =~ ~s(id="bench-function-0")
      assert page =~ ~s(&quot;seq&quot;)
      assert page =~ "seq/2"
    end

    test "a function the module does not have is kept, as an option of its own" do
      page =
        socket(connected())
        |> with_modules()
        |> rpc_step(%{"module" => "lists"})
        |> rpc_step(%{"module" => "lists", "function" => "nope"})
        |> html()

      assert page =~ ~s(value="nope")
    end

    test "changing the module clears the function; keeping the module keeps it" do
      socket =
        socket(connected())
        |> with_modules()
        |> rpc_step(%{"module" => "lists"})
        |> rpc_step(%{"module" => "lists", "function" => "seq"})

      assert hd(socket.assigns.steps)["function"] == "seq"

      kept = rpc_step(socket, %{"module" => "lists", "function" => "seq"})
      assert hd(kept.assigns.steps)["function"] == "seq"

      changed = rpc_step(socket, %{"module" => "Enum", "function" => "seq"})
      assert hd(changed.assigns.steps)["function"] == ""
    end
  end

  describe "scenarios without storing" do
    test "saving says storing is off, and nothing is saved" do
      socket = socket(connected())

      assert {:noreply, same} =
               BenchLive.handle_event("save_scenario", %{"name" => "x"}, socket)

      assert same.assigns.error == "Storing is off, so the scenario was not saved."
      assert same.assigns.scenario_count == 0
    end
  end

  describe "saved scenarios" do
    setup do
      dir =
        Path.join(
          System.tmp_dir!(),
          "beamdash_bench_#{System.unique_integer([:positive])}_#{System.os_time(:nanosecond)}"
        )

      on_exit(fn -> File.rm_rf(dir) end)

      start_supervised!(
        {Beamdash.Store, path: Path.join(dir, "events.sqlite3"), purge_interval: :infinity}
      )

      :ok
    end

    test "a scenario saved with no name gets an automatic one" do
      socket = socket(connected())
      {:noreply, socket} = BenchLive.handle_event("change", plan_params([%{}]), socket)

      assert {:noreply, saved} =
               BenchLive.handle_event("save_scenario", %{"name" => "  "}, socket)

      assert saved.assigns.scenario_count == 1
      assert html(saved) =~ "Scenario "
      assert saved.assigns.error == nil
    end

    test "a saved scenario is listed, and loading it restores its steps" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([%{"label" => "first"}, %{"label" => "second", "rate" => "20"}]),
          socket
        )

      {:noreply, saved} =
        BenchLive.handle_event("save_scenario", %{"name" => "warm up"}, socket)

      assert saved.assigns.scenario_count == 1

      page = html(saved)
      assert page =~ ~s(id="bench-scenarios")
      assert page =~ "warm up"
      assert page =~ ~s(aria-label="Load scenario warm up")

      # the form changes, then the scenario is loaded back
      {:noreply, changed} =
        BenchLive.handle_event("change", plan_params([%{"label" => "other"}]), saved)

      assert {:noreply, loaded} =
               BenchLive.handle_event(
                 "load_scenario",
                 %{"id" => to_string(hd(stored_scenarios()).id)},
                 changed
               )

      assert [%{"label" => "first"}, %{"label" => "second", "rate" => "20"}] =
               loaded.assigns.steps

      assert loaded.assigns.loaded == "warm up"
      # the loaded steps show as text: no step is open for editing
      assert loaded.assigns.editing == nil
      refute html(loaded) =~ ~s(<select name="steps[0][type]")
      assert html(loaded) =~ "RPC"
    end

    test "a load of an id the page did not list is refused" do
      socket = socket(connected())

      assert {:noreply, same} =
               BenchLive.handle_event("load_scenario", %{"id" => "999999"}, socket)

      assert same.assigns.error == "That scenario is not in the list."
      assert same.assigns.steps == socket.assigns.steps
    end

    test "a name longer than 60 characters is refused" do
      socket = socket(connected())
      name = String.duplicate("n", 61)

      assert {:noreply, same} =
               BenchLive.handle_event("save_scenario", %{"name" => name}, socket)

      assert same.assigns.error == "A scenario name is at most 60 characters."
      assert same.assigns.scenario_count == 0
    end
  end

  describe "closing a loaded scenario" do
    test "the close icon starts a new scenario: one blank step, open, with no name" do
      page =
        Phoenix.Component.assign(socket(connected()),
          steps: [Map.merge(@step, %{"type" => "rpc"}), Map.merge(@step, %{"type" => "rpc"})],
          editing: nil,
          loaded: "nightly",
          scenario_name: "nightly",
          error: nil
        )

      assert html(page) =~ ~s(aria-label="Close this scenario and start a new one")

      {:noreply, page} = BenchLive.handle_event("close_scenario", %{}, page)

      assert page.assigns.loaded == nil
      assert page.assigns.scenario_name == ""
      assert page.assigns.editing == 0
      assert [%{"type" => "rpc", "targets" => "active"}] = page.assigns.steps
      refute html(page) =~ ~s(aria-label="Close this scenario and start a new one")
    end

    test "a new scenario that is not saved or loaded has no close icon" do
      page = socket(connected())
      assert page.assigns.loaded == nil
      refute html(page) =~ ~s(aria-label="Close this scenario and start a new one")
    end
  end

  describe "request headers" do
    test "an HTTP step shows its header rows, and a closed step keeps them in hidden inputs" do
      socket = socket(connected())
      headers = %{"0" => %{"name" => "X-Id", "value" => "7"}}

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([
            %{"type" => "http", "method" => "get", "url" => "http://x/y", "headers" => headers},
            %{"type" => "http", "method" => "get", "url" => "http://x/z", "headers" => headers}
          ]),
          socket
        )

      page = html(socket)

      # step 1 is open: its rows are inputs, with a remove and an add button
      assert page =~ ~s(name="steps[0][headers][0][name]")
      assert page =~ ~s(value="X-Id")
      assert page =~ ~s(phx-click="remove_header")
      assert page =~ ~s(phx-click="add_header")
      # step 2 is closed: its rows travel with the form as hidden inputs
      assert page =~ ~s(type="hidden" name="steps[1][headers][0][name]")
      assert page =~ ~s(type="hidden" name="steps[1][headers][0][value]")
    end

    test "add and remove keep the other rows' keys, and a bad step index changes nothing" do
      page = Phoenix.Component.assign(socket(connected()), steps: [@step], editing: 0, error: nil)

      {:noreply, page} = BenchLive.handle_event("add_header", %{"index" => "0"}, page)
      {:noreply, page} = BenchLive.handle_event("add_header", %{"index" => "0"}, page)
      assert [%{"headers" => headers}] = page.assigns.steps
      assert headers |> Map.keys() |> Enum.sort() == ["0", "1"]

      {:noreply, page} =
        BenchLive.handle_event("remove_header", %{"index" => "0", "row" => "0"}, page)

      assert [%{"headers" => headers}] = page.assigns.steps
      assert Map.keys(headers) == ["1"]

      {:noreply, page} = BenchLive.handle_event("add_header", %{"index" => "0"}, page)
      assert [%{"headers" => headers}] = page.assigns.steps
      assert headers |> Map.keys() |> Enum.sort() == ["1", "2"]

      before = page.assigns.steps
      {:noreply, page} = BenchLive.handle_event("add_header", %{"index" => "9"}, page)
      assert page.assigns.steps == before
    end
  end

  describe "import curl" do
    test "Import curl fills the step's method, URL, headers and body from the command" do
      command = "curl -X PUT http://x/y -H 'X-A: 1' -d 'hi'"

      page =
        Phoenix.Component.assign(socket(connected()),
          steps: [Map.merge(@step, %{"type" => "http", "curl" => command})],
          editing: 0,
          error: nil
        )

      {:noreply, page} = BenchLive.handle_event("import_curl", %{"index" => "0"}, page)

      assert [step] = page.assigns.steps

      assert %{"method" => "put", "url" => "http://x/y", "body" => "hi", "curl" => ^command} =
               step

      assert step["headers"] == %{"0" => %{"name" => "X-A", "value" => "1"}}
      assert page.assigns.error == nil
    end

    test "a command that cannot be read is reported by its step, and the step is kept" do
      page =
        Phoenix.Component.assign(socket(connected()),
          steps: [
            Map.merge(@step, %{
              "type" => "http",
              "url" => "http://keep/",
              "curl" => "curl -F a=1 http://x/"
            })
          ],
          editing: 0,
          error: nil
        )

      {:noreply, page} = BenchLive.handle_event("import_curl", %{"index" => "0"}, page)

      assert page.assigns.error == "Step 1: curl option -F is not supported."
      assert [%{"url" => "http://keep/"}] = page.assigns.steps
    end

    test "the import button and the curl box are on an HTTP step" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([%{"type" => "http", "url" => "http://x/"}]),
          socket
        )

      page = html(socket)
      assert page =~ ~s(phx-click="http_panel")
      refute page =~ ~s(name="steps[0][curl]")
    end

    test "Import curl shows the curl box, and Context shows the media type and body" do
      socket = socket(connected())

      {:noreply, socket} =
        BenchLive.handle_event(
          "change",
          plan_params([
            %{"type" => "http", "method" => "post", "url" => "http://x/", "panel" => "curl"}
          ]),
          socket
        )

      page = html(socket)
      assert page =~ ~s(name="steps[0][curl]")
      assert page =~ ~s(phx-click="import_curl")
      refute page =~ ~s(name="steps[0][body]")

      {:noreply, socket} =
        BenchLive.handle_event("http_panel", %{"index" => "0", "panel" => "context"}, socket)

      assert [%{"panel" => "context"}] = socket.assigns.steps
      page = html(socket)
      assert page =~ ~s(name="steps[0][body]")
      assert page =~ ~s(name="steps[0][media_type]")
      refute page =~ ~s(name="steps[0][curl]")
    end

    test "a panel name that is neither is ignored" do
      socket = socket(connected())
      before = socket.assigns.steps

      assert {:noreply, socket} =
               BenchLive.handle_event("http_panel", %{"index" => "0", "panel" => "other"}, socket)

      assert socket.assigns.steps == before
    end
  end

  describe "run history details" do
    defp history_run(id, phases) do
      %{
        id: id,
        at: 1_700_000_000_000,
        node: "n@h",
        data: %{"elapsed_ms" => 2000, "phases" => phases}
      }
    end

    defp series_of(values) do
      Enum.with_index(values, fn calls, sec ->
        %{"sec" => sec, "calls" => calls, "errors" => 0, "avg_ms" => 2.5, "max_ms" => 4.0}
      end)
    end

    test "a history row opens the run's details with a chart per phase, and Close shuts them" do
      phase = %{
        "label" => "sleep",
        "workers" => 2,
        "rate" => nil,
        "ok" => 30,
        "errors" => 0,
        "p99_us" => 3000,
        "series" => series_of([10, 20])
      }

      socket =
        socket(connected())
        |> Phoenix.Component.assign(recent: [history_run(7, [phase])])

      page = html(socket)
      assert page =~ ~s(phx-value-id="7")
      refute page =~ ~s(id="bench-run-dialog")

      socket = open_run(socket, "7")
      page = html(socket)
      assert page =~ ~s(id="bench-run-dialog")
      assert page =~ "1. sleep"
      assert page =~ "Calls per second"
      assert page =~ "Latency per second (ms)"
      assert page =~ ~s(points="0.0,)
      # the k6-style summary, with dashes for the numbers an old run does not have
      assert page =~ "call duration"
      assert page =~ "avg=–"

      socket = close_run(socket)
      refute html(socket) =~ ~s(id="bench-run-dialog")
    end

    test "a run with a failed threshold is marked on its history row and in its summary" do
      phase = %{
        "label" => "sleep",
        "workers" => 1,
        "rate" => nil,
        "ok" => 5,
        "errors" => 0,
        "thresholds" => [%{"name" => "p(95) <= 1ms", "pass" => false, "actual" => "20ms"}]
      }

      socket = socket(connected()) |> Phoenix.Component.assign(recent: [history_run(4, [phase])])
      assert html(socket) =~ "thresholds failed"

      socket = open_run(socket, "4")
      assert html(socket) =~ "✗ p(95) &lt;= 1ms (20ms)" or html(socket) =~ "✗ p(95) <= 1ms (20ms)"
    end

    test "a run the page does not list is not opened" do
      socket = socket(connected()) |> Phoenix.Component.assign(recent: [history_run(7, [])])
      {:noreply, same} = BenchLive.handle_event("show_run", %{"id" => "99"}, socket)
      assert same.assigns.run_detail == nil
    end

    test "a run saved before graphs were kept says so, without charts" do
      phase = %{"label" => "old", "workers" => 1, "rate" => 5, "ok" => 3, "errors" => 0}

      socket =
        socket(connected())
        |> Phoenix.Component.assign(recent: [history_run(3, [phase])])

      socket = open_run(socket, "3")
      page = html(socket)
      assert page =~ "saved before graphs were kept"
      refute page =~ "Calls per second"
    end
  end

  describe "saved runs" do
    setup do
      # unique across VM runs too: unique_integer restarts, and a reused file keeps old rows
      dir =
        Path.join(
          System.tmp_dir!(),
          "beamdash_bench_#{System.unique_integer([:positive])}_#{System.os_time(:nanosecond)}"
        )

      on_exit(fn -> File.rm_rf(dir) end)

      start_supervised!(
        {Beamdash.Store, path: Path.join(dir, "events.sqlite3"), purge_interval: :infinity}
      )

      :ok
    end

    test "a finished run is kept with its node and phase numbers, and listed on the page" do
      socket = socket(connected())

      assert {:noreply, running} =
               BenchLive.handle_event("run", plan_params([%{"rate" => "100"}]), socket)

      ref = running.assigns.run_ref
      assert_receive {:beamdash_bench_done, ^ref, outcome}, 5_000

      assert {:noreply, done} =
               BenchLive.handle_info({:beamdash_bench_done, ref, outcome}, running)

      assert [%{node: node, data: data}] = Beamdash.Store.query(:bench)
      assert node == Atom.to_string(node())
      assert [phase] = data["phases"]
      assert phase["workers"] == 2
      assert phase["rate"] == 100
      assert phase["label"] == ":erlang.node/0"
      assert phase["ok"] > 0

      assert [%{node: ^node}] = done.assigns.recent
    end

    test "a run can be deleted from the history; deleting the open run closes its details" do
      Beamdash.Store.record(:bench, [
        %{
          at: System.os_time(:millisecond),
          node: "n@h",
          data: %{"elapsed_ms" => 1, "phases" => []}
        }
      ])

      [%{id: id} = run] = Beamdash.Store.query(:bench)
      socket = socket(connected()) |> Phoenix.Component.assign(recent: [run], run_detail: run)

      assert {:noreply, socket} =
               BenchLive.handle_event("delete_run", %{"id" => to_string(id)}, socket)

      assert Beamdash.Store.query(:bench) == []
      assert socket.assigns.recent == []
      assert socket.assigns.run_detail == nil
    end

    test "a delete of a run the page does not list is ignored" do
      Beamdash.Store.record(:bench, [
        %{
          at: System.os_time(:millisecond),
          node: "n@h",
          data: %{"elapsed_ms" => 1, "phases" => []}
        }
      ])

      assert {:noreply, _} =
               BenchLive.handle_event("delete_run", %{"id" => "999999"}, socket(connected()))

      assert [_] = Beamdash.Store.query(:bench)
    end
  end

  describe "run progress" do
    test "a running scenario shows its phase, and the bar moves on each tick until the run ends" do
      ref = make_ref()
      socket = socket(connected())

      socket = %{
        socket
        | assigns: Map.merge(socket.assigns, %{running: true, run_ref: ref, run_mon: make_ref()})
      }

      assert {:noreply, socket} =
               BenchLive.handle_info({:beamdash_bench_phase, ref, 2, 3, "checkout", 4000}, socket)

      assert %{n: 2, total: 3, label: "checkout", elapsed_ms: 0, percent: 0} =
               socket.assigns.progress

      # two seconds into a four-second phase: half way, and the next tick is scheduled
      started = System.monotonic_time(:millisecond) - 2000

      socket = %{
        socket
        | assigns:
            Map.put(socket.assigns, :progress, %{socket.assigns.progress | started: started})
      }

      assert {:noreply, socket} = BenchLive.handle_info({:beamdash_bench_tick, ref}, socket)
      assert %{elapsed_ms: elapsed, percent: 50} = socket.assigns.progress
      assert elapsed >= 2000
      assert_receive {:beamdash_bench_tick, ^ref}, 1_000

      # a phase or tick of an earlier run changes nothing
      stale = {:beamdash_bench_phase, make_ref(), 1, 1, "old", 1000}
      assert {:noreply, ^socket} = BenchLive.handle_info(stale, socket)

      assert {:noreply, ^socket} =
               BenchLive.handle_info({:beamdash_bench_tick, make_ref()}, socket)

      # the run's end clears the bar
      assert {:noreply, done} =
               BenchLive.handle_info({:beamdash_bench_done, ref, {:error, "boom"}}, socket)

      assert done.assigns.progress == nil
      refute done.assigns.running
    end

    test "a run shows its progress bar at once, before the first phase starts" do
      socket = socket(connected())

      assert {:noreply, running} = BenchLive.handle_event("run", plan_params(), socket)
      assert html(running) =~ ~s(id="bench-progress")
      assert html(running) =~ "Starting…"

      ref = running.assigns.run_ref
      assert_receive {:beamdash_bench_done, ^ref, _outcome}, 5_000
    end
  end

  describe "the scenario name and the open run" do
    setup do
      dir =
        Path.join(
          System.tmp_dir!(),
          "beamdash_bench_name_#{System.unique_integer([:positive])}_#{System.os_time(:nanosecond)}"
        )

      on_exit(fn -> File.rm_rf(dir) end)

      start_supervised!(
        {Beamdash.Store, path: Path.join(dir, "events.sqlite3"), purge_interval: :infinity}
      )

      :ok
    end

    test "loading a scenario fills the name box with the scenario's name" do
      Beamdash.Store.record(:bench_scenarios, [
        %{
          at: System.os_time(:millisecond),
          node: "n@h",
          data: %{
            "name" => "smoke",
            "steps" => %{"0" => %{"type" => "rpc", "module" => "erlang", "function" => "node"}}
          }
        }
      ])

      [%{id: id}] = stored_scenarios()

      # mounted after the record, so the page lists it
      socket = socket(connected())

      assert {:noreply, socket} =
               BenchLive.handle_event("load_scenario", %{"id" => to_string(id)}, socket)

      assert socket.assigns.scenario_name == "smoke"
      assert html(socket) =~ ~r/name="name"\s+value="smoke"/
    end
  end

  describe "the open run, and saving or deleting scenarios" do
    setup do
      dir =
        Path.join(
          System.tmp_dir!(),
          "beamdash_bench_url_#{System.unique_integer([:positive])}_#{System.os_time(:nanosecond)}"
        )

      on_exit(fn -> File.rm_rf(dir) end)

      start_supervised!(
        {Beamdash.Store, path: Path.join(dir, "events.sqlite3"), purge_interval: :infinity}
      )

      :ok
    end

    test "Format JSON pretty-prints the step's body, and says so when it is not JSON" do
      page = socket(connected())
      step = Map.put(@step, "body", ~s({"a":1}))
      page = Phoenix.Component.assign(page, steps: [step], error: nil)

      {:noreply, page} = BenchLive.handle_event("format_body", %{"index" => "0"}, page)
      assert [%{"body" => body}] = page.assigns.steps
      assert body == "{\n  \"a\": 1\n}"

      bad = Phoenix.Component.assign(page, steps: [Map.put(step, "body", "nope")])
      {:noreply, bad} = BenchLive.handle_event("format_body", %{"index" => "0"}, bad)
      assert bad.assigns.error =~ "not JSON"
    end

    test "saving a name again replaces that scenario, and delete removes it" do
      name = "replace-#{System.unique_integer([:positive])}"
      page = socket(connected())

      {:noreply, page} = BenchLive.handle_event("save_scenario", %{"name" => name}, page)
      {:noreply, page} = BenchLive.handle_event("save_scenario", %{"name" => name}, page)

      assert [%{id: id}] = Enum.filter(stored_scenarios(), &(&1.data["name"] == name))

      {:noreply, page} =
        BenchLive.handle_event("delete_scenario", %{"id" => to_string(id)}, page)

      refute Enum.any?(stored_scenarios(), &(&1.data["name"] == name))
    end

    test "a second close with no run open changes nothing" do
      page = socket(connected())
      assert {:noreply, same} = BenchLive.handle_event("close_run", %{}, page)
      assert same.assigns.run_detail == nil
    end
  end
end
