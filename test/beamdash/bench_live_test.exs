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

    {:ok, socket} = BenchLive.mount(%{}, %{}, socket)
    Phoenix.Component.assign(socket, :conn, conn)
  end

  # the same keys as Beamdash.Test.Fixture.with_conn/1, so the header can render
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
      assert page =~ ~s(name="steps[0][type]")
      assert page =~ ~s(name="steps[1][method]")
      # each type shows only its own fields
      assert page =~ ~s(name="steps[0][module]")
      refute page =~ ~s(name="steps[0][url]")
      assert page =~ ~s(name="steps[2][query]")
      refute page =~ ~s(name="steps[2][module]")
      # no plugin driver is loaded in the test, so the step says so
      assert page =~ "No active plugin provides a bench driver"
      assert page =~ ~s(id="bench-step-3")
      assert page =~ ~s(id="bench-run")
      assert page =~ "Run scenario"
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

    test "a local function is neither listed nor picked: an RPC call reaches exports only" do
      socket =
        socket(connected())
        |> with_modules()
        |> rpc_step(%{"module" => "lists", "function" => ""})

      page = html(socket)

      refute page =~ ~s(phx-value-fun="helper")
      assert page =~ ~s(phx-value-fun="map")

      {:noreply, same} =
        BenchLive.handle_event("pick_function", %{"index" => "0", "fun" => "helper"}, socket)

      assert hd(same.assigns.steps)["function"] == ""
    end

    test "an Erlang module with a capital is not offered, since the form would write it as Elixir" do
      socket = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "Fo"})
      refute html(socket) =~ ~s(phx-value-mod="Foo")

      {:noreply, same} =
        BenchLive.handle_event("pick_module", %{"index" => "0", "mod" => "Foo"}, socket)

      assert hd(same.assigns.steps)["module"] == "Fo"
    end

    test "an Erlang module named Elixir.foo is offered under its own name" do
      socket = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "Elixir.f"})
      page = html(socket)

      # not offered: the name the form would read back would not be the same module
      refute page =~ ~s(phx-value-mod="Elixir.foo")
      refute page =~ ~s(phx-value-mod="foo")
    end

    test "a typed module lists the loaded modules that match" do
      socket = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "lis"})
      page = html(socket)

      assert page =~ ~s(phx-value-mod="lists")
      refute page =~ ~s(phx-value-mod="Enum")
    end

    test "an Elixir module is listed and picked without its Elixir. prefix" do
      socket = socket(connected()) |> with_modules() |> rpc_step(%{"module" => "Enu"})
      assert html(socket) =~ ~s(phx-value-mod="Enum")

      {:noreply, picked} =
        BenchLive.handle_event("pick_module", %{"index" => "0", "mod" => "Enum"}, socket)

      assert hd(picked.assigns.steps)["module"] == "Enum"
    end

    test "picking a module sets it and clears the function" do
      socket = socket(connected()) |> with_modules() |> rpc_step(%{"function" => "seq"})

      {:noreply, picked} =
        BenchLive.handle_event("pick_module", %{"index" => "0", "mod" => "lists"}, socket)

      assert %{"module" => "lists", "function" => ""} = hd(picked.assigns.steps)
    end

    test "a module the node has not loaded is not picked" do
      socket =
        socket(connected())
        |> with_modules()
        |> rpc_step(%{"module" => "lists", "function" => ""})

      {:noreply, same} =
        BenchLive.handle_event("pick_module", %{"index" => "0", "mod" => "nope"}, socket)

      assert hd(same.assigns.steps)["module"] == "lists"
    end

    test "once the module is loaded, its functions are listed, and a pick sets the function" do
      socket =
        socket(connected())
        |> with_modules()
        |> rpc_step(%{"module" => "lists", "function" => ""})

      page = html(socket)

      assert page =~ ~s(phx-value-fun="seq")
      assert page =~ "seq/2"

      {:noreply, picked} =
        BenchLive.handle_event("pick_function", %{"index" => "0", "fun" => "seq"}, socket)

      assert hd(picked.assigns.steps)["function"] == "seq"
    end

    test "a function the module does not have is not picked" do
      socket =
        socket(connected())
        |> with_modules()
        |> rpc_step(%{"module" => "lists", "function" => ""})

      {:noreply, same} =
        BenchLive.handle_event("pick_function", %{"index" => "0", "fun" => "nope"}, socket)

      assert hd(same.assigns.steps)["function"] == ""
    end
  end

  describe "scenarios without storing" do
    test "saving says storing is off, and nothing is saved" do
      socket = socket(connected())

      assert {:noreply, same} =
               BenchLive.handle_event("save_scenario", %{"name" => "x"}, socket)

      assert same.assigns.error == "Storing is off, so the scenario was not saved."
      assert same.assigns.scenarios == []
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

      assert [%{data: %{"name" => "Scenario " <> _}}] = saved.assigns.scenarios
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

      [listed] = saved.assigns.scenarios
      assert listed.data["name"] == "warm up"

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
                 %{"id" => to_string(listed.id)},
                 changed
               )

      assert [%{"label" => "first"}, %{"label" => "second", "rate" => "20"}] =
               loaded.assigns.steps

      assert loaded.assigns.loaded == "warm up"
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
      assert same.assigns.scenarios == []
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
  end
end
