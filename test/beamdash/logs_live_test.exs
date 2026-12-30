defmodule Beamdash.LogsLiveTest do
  # The Logs tab against a real Beamdash.Logs fed by a fixed kubectl script.
  #
  # Phoenix.LiveViewTest's live/live_isolated need the optional lazy_html
  # dependency, which this project does not have, so (as in the Trace and GC
  # tests) the page's callbacks are called directly on a socket. The socket
  # has a transport pid, so the page subscribes this test process; after each
  # render the stream is pruned as LiveView does, so a render shows only the
  # rows sent since the previous one (a reset sends them all).
  use ExUnit.Case, async: false

  alias Beamdash.{Logs, Target}
  alias Beamdash.Test.Fixture
  alias BeamdashWeb.LogsLive
  alias Phoenix.LiveView.{Lifecycle, Socket, Utils}

  @moduletag :capture_log

  @kubectl {:kubectl, %{kubeconfig: nil, namespace: "ns", pod: "p", container: nil}}

  @lines [
    "[warning] cache miss for key user:1",
    "[warning] cache miss for key user:2",
    "[warning] cache miss for key user:3",
    "[error] boom",
    "[warning] cache miss for key user:4",
    "[warning] cache miss for key user:5",
    "[info] hello"
  ]

  @script "printf '" <>
            (@lines
             |> Enum.with_index(1)
             |> Enum.map_join(fn {line, i} ->
               "2026-10-23T12:00:0#{i}Z #{line}\\n"
             end)) <> "'"

  setup do
    {peer, node} = Fixture.start_peer()
    on_exit(fn -> Fixture.stop_peer(peer) end)

    id = System.unique_integer([:positive])
    target = start_supervised!({Target, name: :"lv_target_#{id}"}, id: :target)

    logs =
      start_supervised!(
        {Logs,
         name: :"lv_logs_#{id}",
         target: target,
         source_fun: fn _ -> @kubectl end,
         logs_cmd: fn _args -> {System.find_executable("sh"), ["-c", @script]} end,
         kubectl_logger: false},
        id: :logs
      )

    {:ok, _} = Target.connect(Atom.to_string(node), Fixture.cookie(), target)
    eventually(fn -> Logs.info(logs).status == {:ended, 0} end)
    7 = length(Logs.entries(logs))

    %{logs: logs, target: target, node: node}
  end

  defp eventually(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_until(fun, deadline)
  end

  defp wait_until(fun, deadline) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("condition not met in time")
      true -> Process.sleep(20) && wait_until(fun, deadline)
    end
  end

  defp mount(ctx) do
    socket =
      Beamdash.Test.Fixture.with_conn(%Socket{
        transport_pid: self(),
        private: %{lifecycle: %Lifecycle{}, live_temp: %{}}
      })

    session = %{"logs_server" => ctx.logs, "target" => ctx.target}
    {:ok, socket} = LogsLive.mount(%{}, session, socket)
    socket
  end

  # {html, socket with the stream pruned}
  defp render(socket) do
    html = socket.assigns |> LogsLive.render() |> Phoenix.LiveViewTest.rendered_to_string()
    {html, Lifecycle.after_render(socket)}
  end

  defp event(socket, name, params \\ %{}) do
    {:noreply, socket} = LogsLive.handle_event(name, params, socket)
    socket
  end

  defp info(socket, message) do
    {:noreply, socket} = LogsLive.handle_info(message, socket)
    socket
  end

  # the streamed rows' DOM ids, in order
  defp row_ids(html), do: Regex.scan(~r/id="rows-([^"]+)"/, html) |> Enum.map(&List.last/1)

  # a details header cell whose key is the label, with or without its checkbox
  defp th_key(key),
    do: ~r/<th[^>]*>(?:(?!<\/th>)[\s\S])*?\b#{key}\s*(?:<\/label>|<\/span>)?\s*<\/th>/

  # the text of each row's Message column, in order
  defp messages(html) do
    Regex.scan(~r/<span class="logs-msg"[^>]*>(.*?)<\/span>/s, html)
    |> Enum.map(fn [_, m] -> m |> String.replace(~r/<[^>]+>/, "") |> String.trim() end)
  end

  # the visible text of each coloured term block (tags removed)
  defp pre_texts(html) do
    Regex.scan(~r/<pre class="term-text">(.*?)<\/pre>/s, html)
    |> Enum.map(fn [_, body] -> String.replace(body, ~r/<[^>]+>/, "") end)
  end

  test "a change of connections reaches the page through the bar's hook", ctx do
    {_, socket} = ctx |> mount() |> render()

    assert {:halt, socket} =
             BeamdashWeb.Connection.handle_info(
               {:beamdash_connections, :changed},
               %{socket | view: LogsLive}
             )

    # the rows are sent again, which only the page's own reload does
    {html, _} = render(socket)
    assert messages(html) == ["boom", "cache miss for key user:5", "hello"]
  end

  test "a change of connections does not reload a paused page", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "pause")

    {html, _} = socket |> LogsLive.connections_changed() |> render()

    assert messages(html) == []
  end

  test "rows oldest first, repeats grouped, with counts", ctx do
    {html, _} = ctx |> mount() |> render()

    assert messages(html) == ["boom", "cache miss for key user:5", "hello"]

    assert row_ids(html) == ["g-4", "g-1", "g-7"]
    assert html =~ ~s(phx-hook="LogsScroll")
    assert html =~ ~s(id="logs-scroll-top")
    assert html =~ ~s(id="logs-scroll-bottom")
    assert html =~ ~r/class="count-badge"[^>]*>\s*×5/
    assert html =~ "7 of 7 lines"
    assert html =~ "kubectl logs"
    assert html =~ ~s(id="logs-page")
    assert html =~ ~s(phx-hook="LogExport")
    assert html =~ ~s(id="logs-filter")
    assert html =~ ~s(phx-debounce="250")
    assert html =~ "Stream ended (exit 0)"
    assert html =~ ~s(phx-click="reconnect")
    assert html =~ "Previous container"
  end

  test "a failed source change reports an error without terminating the page", ctx do
    ref = make_ref()
    socket = ctx |> mount() |> Phoenix.Component.assign(source_loading?: true, source_ref: ref)
    {:noreply, socket} = LogsLive.handle_async({:set_source, ref}, {:exit, :timeout}, socket)
    refute socket.assigns.source_loading?
    assert socket.assigns.source_error =~ "Could not change log source"
  end

  test "source snapshot and subsequent batches retain their order", ctx do
    ref = make_ref()
    socket = ctx |> mount() |> Phoenix.Component.assign(source_loading?: true, source_ref: ref)

    {:noreply, socket} =
      LogsLive.handle_info(
        {:beamdash_logs, {:snapshot, ref, socket.assigns.info, Logs.entries(ctx.logs)}},
        socket
      )

    {:noreply, socket} =
      LogsLive.handle_info({:beamdash_logs, {:entries, [new_entry(9, "second")]}}, socket)

    {:noreply, socket} = LogsLive.handle_async({:set_source, ref}, {:ok, :ok}, socket)

    assert Enum.map(socket.assigns.entries, & &1.message) ==
             ["second" | Enum.map(Logs.entries(ctx.logs), & &1.message)]
  end

  test "selecting a Kubernetes log source restarts the shared stream", ctx do
    {html, socket} = ctx |> mount() |> render()
    assert html =~ "Combined"
    assert html =~ "kubectl only"
    assert html =~ "Node only"

    socket = event(socket, "set_source", %{"source" => "node"})
    assert socket.assigns.source_loading?
    ref = socket.assigns.source_ref
    assert_receive {:beamdash_logs, {:snapshot, ^ref, info, entries}}, 5_000

    {:noreply, socket} =
      LogsLive.handle_info({:beamdash_logs, {:snapshot, ref, info, entries}}, socket)

    assert %{source: :direct, mode: :node} = Logs.info(ctx.logs)
    assert socket.assigns.view == :live
    {html, _} = render(socket)
    assert html =~ ~s(phx-value-source="node")
    assert html =~ "logger on"

    socket = event(socket, "set_source", %{"source" => "kubectl"})
    ref = socket.assigns.source_ref
    assert_receive {:beamdash_logs, {:snapshot, ^ref, info, entries}}, 5_000

    {:noreply, socket} =
      LogsLive.handle_info({:beamdash_logs, {:snapshot, ref, info, entries}}, socket)

    assert %{source: :kubectl, mode: :kubectl} = Logs.info(ctx.logs)
    {html, _} = render(socket)
    assert html =~ "kubectl logs"
  end

  test "source options are hidden for a direct connection and invalid selections are ignored",
       ctx do
    socket = mount(ctx)
    direct_info = %{socket.assigns.info | source: :direct, kubectl: nil}
    socket = Phoenix.Component.assign(socket, info: direct_info)
    {html, socket} = render(socket)
    refute html =~ ~s(aria-label="Log source")
    assert event(socket, "set_source", %{"source" => "invalid"}).assigns.info == direct_info
  end

  test "the text filter keeps matching lines and highlights the terms", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, _} = socket |> event("filter", %{"q" => "cache -user:5"}) |> render()

    assert html =~ "4 of 7 lines"
    assert html =~ "<mark>cache</mark>"
    assert messages(html) == ["cache miss for key user:4"]
    # boom no longer separates the runs, so user:4 joins user:1..3
    assert row_ids(html) == ["g-1"]
    assert html =~ ~r/class="count-badge"[^>]*>\s*×4/
  end

  test "the level filter", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("level", %{"level" => "error"}) |> render()

    assert messages(html) == ["boom"]
    assert html =~ "1 of 7 lines"

    {html, _} = socket |> event("level", %{"level" => ""}) |> render()
    assert html =~ "7 of 7 lines"
  end

  test "picking a level says how many lines have no readable level", ctx do
    {_, socket} = ctx |> mount() |> render()
    unreadable = %{new_entry(8, "made-up format line") | level: nil}

    {html, socket} =
      socket
      |> info({:beamdash_logs, {:entries, [unreadable]}})
      |> event("level", %{"level" => "info"})
      |> render()

    assert html =~ "7 of 8 lines"
    assert html =~ "1 of 8 lines have no level"

    {html, _} = socket |> event("level", %{"level" => ""}) |> render()
    refute html =~ "have no level"
  end

  test "Group repeats off shows every line", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("toggle_group") |> render()

    assert row_ids(html) == ~w(e-1 e-2 e-3 e-4 e-5 e-6 e-7)
    refute html =~ "count-badge"
    assert html =~ "7 of 7 lines"

    {html, _} = socket |> event("toggle_group") |> render()
    assert row_ids(html) == ["g-4", "g-1", "g-7"]
  end

  test "expanding a group lists its original lines, masked parts marked", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("toggle_row", %{"id" => "g-1"}) |> render()

    # only the expanded row is sent again
    assert row_ids(html) == ["g-1"]
    assert html =~ ~s(aria-expanded="true")

    for n <- 1..3 do
      assert html =~ ~s(user:<span class="var">#{n}</span>)
    end

    # a line's metadata opens on click
    {html, socket} = socket |> event("toggle_entry", %{"id" => "2", "row" => "g-1"}) |> render()
    assert html =~ ~s(class="props")
    assert "cache miss for key user:2" in pre_texts(html)

    {html, _} = socket |> event("toggle_row", %{"id" => "g-1"}) |> render()
    assert row_ids(html) == ["g-1"]
    refute html =~ ~s(class="var")
  end

  test "an expanded group stays open when a re-sent line rebuilds the rows", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("toggle_row", %{"id" => "g-1"}) |> render()
    assert html =~ ~s(aria-expanded="true")

    socket =
      info(socket, {:beamdash_logs, {:entries, [%{new_entry(3, "again") | node: ctx.node}]}})

    {html, _} = render(socket)
    assert html =~ ~s(aria-expanded="true")
    assert html =~ ~s(user:<span class="var">3</span>)
  end

  test "an open group stays open when its newest line gets a continuation", ctx do
    script =
      "printf '2026-10-23T12:00:01Z [info] cache miss for key user:1\\n'; " <>
        "printf '2026-10-23T12:00:01Z [info] cache miss for key user:2\\n'; " <>
        "sleep 1; printf '2026-10-23T12:00:01Z     at line 1\\n'; sleep 3"

    logs =
      start_supervised!(
        {Logs,
         name: :"lv_cont_#{System.unique_integer([:positive])}",
         target: ctx.target,
         source_fun: fn _ -> @kubectl end,
         logs_cmd: fn _args -> {System.find_executable("sh"), ["-c", script]} end,
         kubectl_logger: false},
        id: :cont_logs
      )

    ctx = %{ctx | logs: logs}
    socket = mount(ctx)
    eventually(fn -> length(Logs.entries(logs)) == 2 end)

    {html, socket} = socket |> pump() |> render()
    [group] = row_ids(html)
    {html, socket} = socket |> event("toggle_row", %{"id" => group}) |> render()
    assert html =~ ~s(aria-expanded="true")

    eventually(fn -> Enum.any?(Logs.entries(logs), &(&1.message =~ "at line 1")) end)
    {html, _} = socket |> pump() |> render()
    assert html =~ ~s(aria-expanded="true")
  end

  test "an expanded group stays open when eviction trims its oldest line", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    socket = info(socket, {:beamdash_logs, {:entries, [new_entry(1, "alpha")]}})
    socket = info(socket, {:beamdash_logs, {:entries, Enum.map(4..2//-1, &similar/1)}})

    socket =
      info(socket, {:beamdash_logs, {:entries, Enum.map(2000..5//-1, &new_entry(&1, "idle"))}})

    {html, socket} = render(socket)
    [_alpha, group, _idle] = row_ids(html)
    {html, socket} = socket |> event("toggle_row", %{"id" => group}) |> render()
    assert html =~ ~s(aria-expanded="true")

    socket =
      info(
        socket,
        {:beamdash_logs, {:entries, [new_entry(2002, "idle"), new_entry(2001, "idle")]}}
      )

    {html, _} = render(socket)
    assert html =~ ~s(aria-expanded="true")
  end

  test "a single line opens its full message and metadata", ctx do
    {_, socket} = ctx |> mount() |> render()

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 4)}",
        "row" => "g-#{page_id(socket, 4)}"
      })
      |> render()

    assert row_ids(html) == ["g-4"]
    assert "boom" in pre_texts(html)
    assert html =~ ~s(class="props")
  end

  test "switching the output format re-renders an open line", ctx do
    {_, socket} = ctx |> mount() |> render()

    {_, socket} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 4)}",
        "row" => "g-#{page_id(socket, 4)}"
      })
      |> render()

    {html, _} = socket |> event("term_view", %{"view" => "raw"}) |> render()

    assert html =~ ~r/aria-selected="true"[^>]*phx-value-view="raw"/
    assert html =~ "<pre>boom</pre>"
  end

  test "Tree view shows a JSON line as a tree", ctx do
    {_, socket} = ctx |> mount() |> render()
    message = ~S|{"event":"ready","items":[1,2]}|

    socket = info(socket, {:beamdash_logs, {:entries, [new_entry(8, message)]}})
    {_, socket} = render(socket)

    {_, socket} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 8)}",
        "row" => "g-#{page_id(socket, 8)}"
      })
      |> render()

    {html, _} = socket |> event("term_view", %{"view" => "tree"}) |> render()

    assert html =~ ~r/aria-selected="true"[^>]*phx-value-view="tree"/
    assert html =~ ~s(class="term-tree")
    refute html =~ "Tree needs a JSON message"
  end

  test "Tree view on a plain-text line falls back to Pretty with a note", ctx do
    {_, socket} = ctx |> mount() |> render()

    {_, socket} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 4)}",
        "row" => "g-#{page_id(socket, 4)}"
      })
      |> render()

    {html, _} = socket |> event("term_view", %{"view" => "tree"}) |> render()

    assert html =~ "Tree needs a JSON message. Showing Pretty."
    assert "boom" in pre_texts(html)
  end

  test "JSON log messages display escaped keys and values with the original available", ctx do
    {_, socket} = ctx |> mount() |> render()

    message =
      ~S|{"event":"<script>alert(1)</script>","count":3,"nested":{"ok":true},"items":[1,2]}|

    socket = info(socket, {:beamdash_logs, {:entries, [new_entry(8, message)]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 8)}",
        "row" => "g-#{page_id(socket, 8)}"
      })
      |> render()

    assert html =~ ~s(class="logs-json")
    assert html =~ "event"
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<script>alert(1)</script>"
    assert html =~ "nested"
    assert html =~ "Original message"
  end

  test "a JSON line's module that already has the Elixir prefix is linked once", ctx do
    {_, socket} = ctx |> mount() |> render()
    entry = %{new_entry(14, "boom") | where: "Elixir.Beamdash.Worker", json_line?: false}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 14)}",
        "row" => "g-#{page_id(socket, 14)}"
      })
      |> render()

    assert html =~ "mod=Elixir.Beamdash.Worker"
    refute html =~ "Elixir.Elixir"
  end

  test "a closure's where still links to its module", ctx do
    {_, socket} = ctx |> mount() |> render()
    entry = %{new_entry(15, "boom") | where: "Beamdash.Worker:-run/2-fun-0-/0", json_line?: false}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 15)}",
        "row" => "g-#{page_id(socket, 15)}"
      })
      |> render()

    assert html =~ "/modules?module=Elixir.Beamdash.Worker"
  end

  test "a JSON line's level, mfa and text get the same formatting as a plain line", ctx do
    {_, socket} = ctx |> mount() |> render()
    message = ~S|{"level":"error","mfa":"Elixir.Beamdash.Worker:run/2","text":"got {ok,[1,2]}"}|
    entry = %{new_entry(16, message) | json_line?: true}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 16)}",
        "row" => "g-#{page_id(socket, 16)}"
      })
      |> render()

    assert html =~ ~s(<span class="lvl lvl-error">error</span>)
    assert html =~ "mod=Elixir.Beamdash.Worker"
    assert html =~ "got {ok, [1, 2]}"
  end

  test "a JSON line's aliased level and module keys are formatted like their canonical keys",
       ctx do
    {_, socket} = ctx |> mount() |> render()
    message = ~S|{"severity":"warn","module":"Beamdash.Worker"}|
    entry = %{new_entry(17, message) | json_line?: true}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 17)}",
        "row" => "g-#{page_id(socket, 17)}"
      })
      |> render()

    assert html =~ ~s(<span class="lvl lvl-warning">warning</span>)
    assert html =~ "mod=Elixir.Beamdash.Worker"
  end

  test "a JSON line's pid links to its process when a node is attached", ctx do
    {_, socket} = ctx |> mount() |> render()
    entry = %{new_entry(18, ~S|{"pid":"<0.1.0>"}|) | json_line?: true}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 18)}",
        "row" => "g-#{page_id(socket, 18)}"
      })
      |> render()

    assert html =~ ~s(class="proc-link")
  end

  test "JSON values that are not strings or MFAs get no links and keep their text", ctx do
    {_, socket} = ctx |> mount() |> render()
    message = ~S|{"mfa":null,"where":"a free text","level":5,"pid":1234}|
    entry = %{new_entry(19, message) | json_line?: true}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 19)}",
        "row" => "g-#{page_id(socket, 19)}"
      })
      |> render()

    refute html =~ "mod=null"
    refute html =~ "proc-link"
    assert html =~ "a free text"
    assert html =~ "<pre>5</pre>"
    assert html =~ "1234"
  end

  test "selecting a field of an Erlang term filters the lines to that field's value", ctx do
    {_, socket} = ctx |> mount() |> render()

    socket =
      info(
        socket,
        {:beamdash_logs,
         {:entries,
          [
            new_entry(30, "state #st{count = 3,name = fixture}"),
            new_entry(31, "state #st{count = 4,name = other}")
          ]}}
      )

    {_, socket} = render(socket)

    {html, socket} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 30)}",
        "row" => "g-#{page_id(socket, 30)}"
      })
      |> render()

    assert html =~ ~s(name="pairs[]" value="count=3")

    {html, socket} =
      socket |> event("field_filter", %{"pairs" => ["count=3"]}) |> render()

    assert socket.assigns.filter_text == "count=3"
    assert "state #st{count = 3,name = fixture}" in messages(html)
    refute "state #st{count = 4,name = other}" in messages(html)
  end

  test "checked fields join the text filter and keep the terms already typed", ctx do
    {_, socket} = ctx |> mount() |> render()

    socket =
      info(
        socket,
        {:beamdash_logs,
         {:entries,
          [
            new_entry(34, "state #st{count = 3,name = fixture}"),
            new_entry(35, "state #st{count = 4,name = other}")
          ]}}
      )

    {_, socket} = render(socket)
    {_, socket} = socket |> event("filter", %{"q" => "state"}) |> render()
    {html, socket} = socket |> event("field_filter", %{"pairs" => ["name=other"]}) |> render()

    assert socket.assigns.filter_text == "state name=other"
    assert "state #st{count = 4,name = other}" in messages(html)
    refute "state #st{count = 3,name = fixture}" in messages(html)
  end

  test "a JSON line's fields filter the lines the same way", ctx do
    {_, socket} = ctx |> mount() |> render()

    socket =
      info(
        socket,
        {:beamdash_logs,
         {:entries,
          [
            %{new_entry(32, ~S|{"count":3,"name":"fixture"}|) | json_line?: true},
            %{new_entry(33, ~S|{"count":4,"name":"other"}|) | json_line?: true}
          ]}}
      )

    {_, socket} = render(socket)

    {html, socket} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 32)}",
        "row" => "g-#{page_id(socket, 32)}"
      })
      |> render()

    assert html =~ ~s(name="pairs[]" value="count=3")

    {html, _} = socket |> event("field_filter", %{"pairs" => ["count=3"]}) |> render()

    assert "{&quot;count&quot;:3,&quot;name&quot;:&quot;fixture&quot;}" in messages(html)
    refute "{&quot;count&quot;:4,&quot;name&quot;:&quot;other&quot;}" in messages(html)
  end

  test "a struct in a JSON text value gets its items in the details under that value", ctx do
    {_, socket} = ctx |> mount() |> render()

    struct = ~S|%{"campaign_id" => "298821", "event" => "impression"}|
    message = Jason.encode!(%{"level" => "info", "text" => "bid " <> struct})

    socket =
      info(socket, {:beamdash_logs, {:entries, [%{new_entry(40, message) | json_line?: true}]}})

    {_, socket} = render(socket)

    {html, socket} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 40)}",
        "row" => "g-#{page_id(socket, 40)}"
      })
      |> render()

    assert html =~ ~s(aria-label="Fields in text")
    assert html =~ ~s(name="pairs[]" value="campaign_id=298821")

    {html, _} = socket |> event("field_filter", %{"pairs" => ["campaign_id=298821"]}) |> render()
    escaped = message |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
    assert escaped in messages(html)
  end

  test "a plain message's embedded terms are pretty-printed", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = info(socket, {:beamdash_logs, {:entries, [new_entry(13, "got {ok,[1,2]}")]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 13)}",
        "row" => "g-#{page_id(socket, 13)}"
      })
      |> render()

    assert "got {ok, [1, 2]}" in pre_texts(html)
  end

  test "a nested JSON message keeps the line's own metadata", ctx do
    {_, socket} = ctx |> mount() |> render()
    entry = %{new_entry(9, ~S|{"a":1}|) | meta: [{"request_id", "abc"}]}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 9)}",
        "row" => "g-#{page_id(socket, 9)}"
      })
      |> render()

    assert html =~ ~s(class="logs-json")
    assert html =~ ~s(class="props")
    assert html =~ "request_id"
  end

  test "details colour the level and link the line's function to source, trace and profile",
       ctx do
    {_, socket} = ctx |> mount() |> render()
    entry = %{new_entry(12, "boom") | level: :error, where: "Beamdash.Worker:run/2"}

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 12)}",
        "row" => "g-#{page_id(socket, 12)}"
      })
      |> render()

    assert html =~ ~s(<span class="lvl lvl-error">error</span>)
    assert html =~ "/modules?module=Elixir.Beamdash.Worker"
    assert html =~ "/trace?"
    assert html =~ "/profile?"
    assert html =~ "mod=Elixir.Beamdash.Worker"
    assert html =~ "fun=run"
    assert html =~ "arity=2"
  end

  test "a JSON message's fields are listed once in details", ctx do
    {_, socket} = ctx |> mount() |> render()
    message = ~S|{"level":"info","module":"app.worker","count":3}|

    entry = %{
      new_entry(9, message)
      | where: "app.worker",
        meta: [{"count", "3"}],
        json_line?: true
    }

    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 9)}",
        "row" => "g-#{page_id(socket, 9)}"
      })
      |> render()

    for key <- ~w(level module count) do
      assert length(Regex.scan(th_key(key), html)) == 1
    end
  end

  test "a JSON message's time is listed once in details", ctx do
    {_, socket} = ctx |> mount() |> render()
    message = ~S|{"time":"2026-10-23T12:00:09Z","count":3}|

    entry = %{new_entry(10, message) | json_line?: true}
    socket = info(socket, {:beamdash_logs, {:entries, [entry]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 10)}",
        "row" => "g-#{page_id(socket, 10)}"
      })
      |> render()

    assert length(Regex.scan(th_key("time"), html)) == 1
  end

  test "non-JSON messages remain plain text in details", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = info(socket, {:beamdash_logs, {:entries, [new_entry(8, "{not json}")]}})
    {_, socket} = render(socket)

    {html, _} =
      socket
      |> event("toggle_entry", %{
        "id" => "#{page_id(socket, 8)}",
        "row" => "g-#{page_id(socket, 8)}"
      })
      |> render()

    assert html =~ "{not json}"
    refute html =~ ~s(class="logs-json")
  end

  test "a message that is a bare JSON number, string or null stays plain text", ctx do
    for {message, id} <- [{"42", 8}, {"null", 9}, {~S|"done"|, 10}, {"true", 11}] do
      {_, socket} = ctx |> mount() |> render()
      socket = info(socket, {:beamdash_logs, {:entries, [new_entry(id, message)]}})
      {_, socket} = render(socket)

      {html, _} =
        socket
        |> event("toggle_entry", %{
          "id" => "#{page_id(socket, id)}",
          "row" => "g-#{page_id(socket, id)}"
        })
        |> render()

      refute html =~ ~s(class="logs-json"), message
      assert html =~ ~s(<pre class="term-text">), message
    end
  end

  test "Show all like this sets a pattern; the chip clears it", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("like", %{"id" => "g-1"}) |> render()

    assert row_ids(html) == ~w(e-1 e-2 e-3 e-5 e-6)
    assert html =~ "5 of 7 lines"
    assert html =~ "pattern:"
    assert html =~ "cache miss for key user:#"
    assert html =~ ~s(aria-label="Remove pattern filter")
    refute html =~ "boom"

    {html, _} = socket |> event("clear_pattern") |> render()
    refute html =~ "pattern:"
    assert row_ids(html) == ["g-4", "g-1", "g-7"]
  end

  test "Copy pushes a group's raw lines, oldest first", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "export", %{"id" => "g-1", "mode" => "copy"})

    assert [["logs-export", %{name: name, text: text, mode: "copy"}]] =
             Utils.get_push_events(socket)

    assert name =~ ~r/^#{Regex.escape(Atom.to_string(ctx.node))}-\d{8}-\d{6}\.log$/
    lines = String.split(text, "\n")
    assert length(lines) == 5

    # the similar lines, oldest first; boom (second 4) is not in the group
    for {line, {second, n}} <- Enum.zip(lines, [{1, 1}, {2, 2}, {3, 3}, {5, 4}, {6, 5}]) do
      assert line =~ ~r/^2026-10-23T12:00:0#{second}Z \[warning\] cache miss for key user:#{n}$/
    end
  end

  test "Download all pushes every line passing the filters", ctx do
    {_, socket} = ctx |> mount() |> render()

    socket =
      socket
      |> event("level", %{"level" => "warning"})
      |> event("export", %{"id" => "all", "mode" => "download"})

    assert [["logs-export", %{text: text, mode: "download"}]] = Utils.get_push_events(socket)
    lines = String.split(text, "\n")
    assert length(lines) == 6
    assert hd(lines) =~ "user:1"
    assert Enum.at(lines, 3) =~ "[error] boom"
    assert List.last(lines) =~ "user:5"
  end

  describe "lines from several nodes" do
    test "the node checkboxes show and hide each node's lines", ctx do
      {_, socket} = ctx |> mount() |> render()
      {html, socket} = render(socket)
      refute html =~ ~s(id="logs-nodes")

      other = %{
        new_entry(20, "from another node")
        | node: :other@host,
          at: ~U[2026-10-23 12:00:10Z]
      }

      socket = info(socket, {:beamdash_logs, {:entries, [other]}})
      {html, socket} = render(socket)

      assert html =~ ~s(id="logs-nodes")
      assert html =~ "other@host"
      assert html =~ "(disconnected)"
      assert html =~ "from another node"

      {html, socket} = socket |> event("node_check", %{"node" => "other@host"}) |> render()
      refute html =~ "from another node"
      refute html =~ "No nodes selected"

      {html, _} =
        socket |> event("node_check", %{"node" => Atom.to_string(ctx.node)}) |> render()

      assert html =~ "No nodes selected"
      refute html =~ "from another node"
    end
  end

  # the page's id for the entry Logs numbered `logs_id`
  defp page_id(socket, logs_id) do
    %{id: id} = Enum.find(socket.assigns.entries, &(&1.logs_id == logs_id))
    id
  end

  defp new_entry(id, message) do
    %{
      id: id,
      node: nil,
      at: ~U[2026-10-23 12:00:09.123456Z],
      level: :info,
      pid: nil,
      where: nil,
      message: message,
      meta: [],
      json_line?: false,
      raw: "2026-10-23T12:00:09.123456Z [info] #{message}"
    }
  end

  test "new lines arrive at the top; a similar one joins the top row", ctx do
    {_, socket} = ctx |> mount() |> render()

    {html, socket} =
      socket
      |> info({:beamdash_logs, {:entries, [%{new_entry(8, "hello") | node: ctx.node}]}})
      |> render()

    assert row_ids(html) == ["g-7"]
    assert html =~ ~r/class="count-badge"[^>]*>\s*×2/
    assert html =~ "8 of 8 lines"
    assert html =~ "12:00:09.123"

    {html, _} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(9, "other")]}}) |> render()

    assert row_ids(html) == ["g-9"]
    assert html =~ "9 of 9 lines"
  end

  test "a pid links to its process while a node is attached", ctx do
    {_, socket} = ctx |> mount() |> render()
    init = :erpc.call(ctx.node, :erlang, :whereis, [:init])
    local = Beamdash.Format.pid(init, :erlang)
    printed = Target.localize_pid("<0.86.0>", ctx.node)
    refute printed == "<0.86.0>"

    entries = [
      %{new_entry(8, "from the handler") | pid: local},
      %{new_entry(9, "from a text line") | pid: "<0.86.0>"},
      %{new_entry(10, "from an Elixir line") | pid: "#PID<0.86.0>"},
      %{new_entry(11, "not a pid") | pid: "worker"}
    ]

    {html, socket} = socket |> info({:beamdash_logs, {:entries, entries}}) |> render()
    href = &~s(href="/processes?pid=#{URI.encode_www_form(&1)}")
    shown = local |> String.replace("<", "&lt;") |> String.replace(">", "&gt;")
    assert html =~ ~r/#{Regex.escape(href.(local))}[^>]*>#{shown}</
    assert html =~ ~r/#{Regex.escape(href.(printed))}[^>]*>&lt;0.86.0&gt;</
    assert html =~ ~r/#{Regex.escape(href.(printed))}[^>]*>#PID&lt;0.86.0&gt;</
    assert html =~ ~r/<span>worker<\/span>/

    {html, _} =
      socket
      |> Phoenix.Component.assign(status: :disconnected)
      |> info({:beamdash_logs, {:entries, [%{new_entry(12, "detached") | pid: local}]}})
      |> render()

    refute html =~ "proc-link"
  end

  # a Logs that starts empty, so the test's own entries number from 1
  defp empty_logs(ctx) do
    id = System.unique_integer([:positive])

    logs =
      start_supervised!(
        {Logs,
         name: :"lv_empty_logs_#{id}",
         target: ctx.target,
         source_fun: fn _ -> @kubectl end,
         logs_cmd: fn _args -> {System.find_executable("sh"), ["-c", "true"]} end,
         kubectl_logger: false},
        id: :empty_logs
      )

    eventually(fn -> Logs.info(logs).status == {:ended, 0} end)
    [] = Logs.entries(logs)
    %{ctx | logs: logs}
  end

  defp similar(id), do: %{new_entry(id, "cache miss for key user:#{id}") | level: :warning}
  defp boom(id), do: %{new_entry(id, "boom") | level: :error}

  # entries first..last (similar) sent in batches (newest first) of `size`,
  # rendering after each; {the last render, socket}
  defp feed(socket, first, last, size) do
    first..last
    |> Enum.chunk_every(size)
    |> Enum.reduce({"", socket}, fn ids, {_, socket} ->
      batch = ids |> Enum.reverse() |> Enum.map(&similar/1)
      socket |> info({:beamdash_logs, {:entries, batch}}) |> render()
    end)
  end

  # applies the Logs messages already sent, until none arrive for 200 ms
  defp pump(socket) do
    receive do
      {:beamdash_logs, _} = message -> socket |> info(message) |> pump()
    after
      200 -> socket
    end
  end

  defp stream_ops(socket), do: socket.assigns.streams.rows

  defp rendered_ids(socket), do: socket.assigns.rendered |> Map.keys() |> Enum.sort()

  # three distinct lines (newest first), enough to push a row out of the window
  defp distinct_rows, do: [new_entry(14, "gamma"), new_entry(13, "beta"), new_entry(12, "alpha")]

  test "a batch of similar lines is folded, then inserted once", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    socket = info(socket, {:beamdash_logs, {:entries, Enum.map(3..1//-1, &similar/1)}})

    assert [{"rows-g-1", -1, %{count: 3}, _, _}] = stream_ops(socket).inserts

    {html, socket} = render(socket)
    assert row_ids(html) == ["g-1"]
    assert html =~ ~r/class="count-badge"[^>]*>\s*×3/

    # a mixed batch: both similar lines join g-1 across boom, which moves to
    # the bottom; boom's row is new, each row is sent once
    batch = [similar(6), boom(5), similar(4)]
    socket = info(socket, {:beamdash_logs, {:entries, batch}})
    assert Enum.map(stream_ops(socket).inserts, &elem(&1, 0)) == ~w(rows-g-1 rows-g-5)
    assert stream_ops(socket).deletes == ["rows-g-1"]
    {html, _} = render(socket)
    assert html =~ ~r/class="count-badge"[^>]*>\s*×5/
  end

  test "a similar line joins a row 3 rows back, which moves to the bottom", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    {_, socket} = socket |> info({:beamdash_logs, {:entries, [similar(1)]}}) |> render()

    {_, socket} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(2, "alpha")]}}) |> render()

    {_, socket} = socket |> info({:beamdash_logs, {:entries, [new_entry(3, "beta")]}}) |> render()

    {_, socket} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(4, "gamma")]}}) |> render()

    socket = info(socket, {:beamdash_logs, {:entries, [similar(5)]}})
    assert stream_ops(socket).deletes == ["rows-g-1"]
    assert Enum.map(stream_ops(socket).inserts, &elem(&1, 0)) == ["rows-g-1"]
    assert hd(socket.assigns.window).id == "g-1"
    {html, _} = render(socket)
    assert html =~ ~r/class="count-badge"[^>]*>\s*×2/
  end

  test "a similar line 5 rows back starts a new row", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    {_, socket} = socket |> info({:beamdash_logs, {:entries, [similar(1)]}}) |> render()

    {_, socket} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(2, "alpha")]}}) |> render()

    {_, socket} = socket |> info({:beamdash_logs, {:entries, [new_entry(3, "beta")]}}) |> render()

    {_, socket} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(4, "gamma")]}}) |> render()

    {_, socket} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(5, "delta")]}}) |> render()

    socket = info(socket, {:beamdash_logs, {:entries, [similar(6)]}})
    assert stream_ops(socket).deletes == []
    assert Enum.map(stream_ops(socket).inserts, &elem(&1, 0)) == ["rows-g-6"]
  end

  test "rows keep working when lines leave the 2,000-line buffer", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    {html, socket} = feed(socket, 1, 2_005, 401)

    # the top row is trimmed to the kept lines and keeps its DOM id
    assert row_ids(html) == ["g-1"]
    assert html =~ ~r/class="count-badge"[^>]*>\s*×2000/
    assert html =~ "2000 of 2000 lines"
    assert html =~ ~s(phx-value-entry="2005")
    top = hd(socket.assigns.window)
    assert top.id == "g-1" and top.count == 2_000 and length(top.ids) == 2_000
    assert {hd(top.ids), List.last(top.ids)} == {2_005, 6}

    # Expand, by the page's row id (Group.group/1 now gives g-6)
    {html, socket} =
      socket |> event("toggle_row", %{"id" => "g-1", "entry" => "2005"}) |> render()

    assert row_ids(html) == ["g-1"]
    assert html =~ ~s(aria-expanded="true")
    assert html =~ ~s(user:<span class="var">6</span>)
    refute html =~ ~s(user:<span class="var">5</span>)

    # Copy: the 2,000 kept lines, oldest first
    socket = event(socket, "export", %{"id" => "g-1", "entry" => "2005", "mode" => "copy"})
    assert [["logs-export", %{text: text, lines: 2_000}]] = Utils.get_push_events(socket)
    lines = String.split(text, "\n")
    assert length(lines) == 2_000
    assert hd(lines) =~ ~r/user:6$/
    assert List.last(lines) =~ ~r/user:2005$/

    # Show all like this
    {html, socket} = socket |> event("like", %{"id" => "g-1", "entry" => "2005"}) |> render()
    assert html =~ "2000 of 2000 lines"
    assert html =~ "pattern:"
    {html, socket} = socket |> event("clear_pattern") |> render()

    # after the reset the row is g-6, still expanded (the state follows the
    # group's newest line at expand time, not only its row id)
    assert row_ids(html) == ["g-6"]
    assert html =~ ~s(aria-expanded="true")
    assert html =~ ~s(user:<span class="var">2005</span>)

    # one more line joins it, still 2,000
    {html, socket} = feed(socket, 2_006, 2_006, 1)
    assert row_ids(html) == ["g-6"]
    assert html =~ ~r/class="count-badge"[^>]*>\s*×2000/
    assert length(hd(socket.assigns.window).ids) == 2_000
  end

  test "a rendered row whose lines were all evicted is deleted", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    {_, socket} = feed(socket, 1, 10, 10)
    {_, socket} = socket |> info({:beamdash_logs, {:entries, [boom(11)]}}) |> render()
    {_, socket} = socket |> info({:beamdash_logs, {:entries, distinct_rows()}}) |> render()
    {_, socket} = feed(socket, 15, 2_000, 1_986)

    # 1..10 are evicted: their row goes, the others stay
    socket = info(socket, {:beamdash_logs, {:entries, Enum.map(2_010..2_001//-1, &similar/1)}})
    assert stream_ops(socket).deletes == ["rows-g-1"]
    assert rendered_ids(socket) == ~w(g-11 g-12 g-13 g-14 g-15)
    {html, socket} = render(socket)
    assert html =~ "2000 of 2000 lines"

    # then boom, then alpha
    socket = info(socket, {:beamdash_logs, {:entries, [similar(2_011)]}})
    assert stream_ops(socket).deletes == ["rows-g-11"]
    {_, socket} = render(socket)

    socket = info(socket, {:beamdash_logs, {:entries, [similar(2_012)]}})
    assert stream_ops(socket).deletes == ["rows-g-12"]
    {_, socket} = render(socket)

    # beta and gamma go, and g-15, which holds 15 too, is trimmed to 2,000
    socket = info(socket, {:beamdash_logs, {:entries, Enum.map(2_015..2_013//-1, &similar/1)}})
    assert Enum.sort(stream_ops(socket).deletes) == ["rows-g-13", "rows-g-14"]

    assert {"rows-g-15", _, %{count: 2_000}, _, _} =
             List.keyfind(stream_ops(socket).inserts, "rows-g-15", 0)

    {html, _} = render(socket)
    assert row_ids(html) == ["g-15"]
    assert html =~ ~r/class="count-badge"[^>]*>\s*×2000/
  end

  test "snapshots of expanded rows that were deleted are dropped", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    {_, socket} = feed(socket, 1, 10, 10)
    {_, socket} = socket |> info({:beamdash_logs, {:entries, [boom(11)]}}) |> render()
    {_, socket} = socket |> info({:beamdash_logs, {:entries, distinct_rows()}}) |> render()
    {_, socket} = feed(socket, 15, 2_000, 1_986)

    # expand the oldest group (1..10) and the newest one
    {_, socket} = socket |> event("toggle_row", %{"id" => "g-1"}) |> render()
    {_, socket} = socket |> event("toggle_row", %{"id" => "g-15"}) |> render()
    assert Map.keys(socket.assigns.expanded) |> Enum.sort() == ["g-1", "g-15"]

    # all of 1..10 are evicted: the row is deleted, its snapshot goes too
    socket = info(socket, {:beamdash_logs, {:entries, Enum.map(2_010..2_001//-1, &similar/1)}})
    assert stream_ops(socket).deletes == ["rows-g-1"]
    assert Map.keys(socket.assigns.expanded) == ["g-15"]
    {html, _} = render(socket)
    assert html =~ ~s(aria-expanded="true")
  end

  test "an expanded group keeps its lines while newer similar ones arrive", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    {_, socket} = feed(socket, 1, 3, 3)
    {html, socket} = socket |> event("toggle_row", %{"id" => "g-1"}) |> render()
    assert html =~ ~s(aria-expanded="true")

    {html, socket} = feed(socket, 4, 6, 3)
    assert row_ids(html) == ["g-1"]
    # the header has the new count and newest text
    assert html =~ ~r/class="count-badge"[^>]*>\s*×6/
    assert messages(html) == ["cache miss for key user:6"]
    # the block still lists the lines it was expanded with
    for n <- 1..3, do: assert(html =~ ~s(user:<span class="var">#{n}</span>))
    for n <- 4..6, do: refute(html =~ ~s(user:<span class="var">#{n}</span>))
    assert html =~ "+3 newer"
    assert html =~ ~s(phx-click="refresh_row")

    {html, _} = socket |> event("refresh_row", %{"id" => "g-1", "entry" => "6"}) |> render()
    assert row_ids(html) == ["g-1"]
    for n <- 1..6, do: assert(html =~ ~s(user:<span class="var">#{n}</span>))
    refute html =~ "newer"
  end

  defp hit(id), do: %{new_entry(id, "cache hit") | level: :warning}

  test "evicting lines the oldest rendered row does not have leaves it alone", ctx do
    {_, socket} = ctx |> empty_logs() |> mount() |> render()
    {_, socket} = socket |> event("filter", %{"q" => "cache"}) |> render()

    # hidden boom 1..5, then rows: user 6..10 (oldest), hit 11, user 12..2000
    batch = Enum.map(1..5, &boom/1) ++ Enum.map(6..10, &similar/1) ++ [hit(11)]
    {_, socket} = socket |> info({:beamdash_logs, {:entries, Enum.reverse(batch)}}) |> render()
    {html, socket} = feed(socket, 12, 2_000, 1_989)
    assert html =~ "1995 of 2000 lines"

    # every similar line from 6 on joins g-6 (hit 11 is the only row above it),
    # so evicting boom 1, which no rendered row shows, sends only g-6
    socket = info(socket, {:beamdash_logs, {:entries, [similar(2_001)]}})
    assert Enum.map(stream_ops(socket).inserts, &elem(&1, 0)) == ["rows-g-6"]
    {_, socket} = render(socket)

    # boom 2..5 and user 6 go: g-6 is trimmed and sent
    socket = info(socket, {:beamdash_logs, {:entries, Enum.map(2_006..2_002//-1, &similar/1)}})

    assert {"rows-g-6", _, %{count: 1_999}, _, _} =
             List.keyfind(stream_ops(socket).inserts, "rows-g-6", 0)
  end

  test "Copy feedback from the hook shows until the next event", ctx do
    {_, socket} = ctx |> mount() |> render()

    {html, socket} =
      socket |> event("export_done", %{"ok" => true, "lines" => 3}) |> render()

    assert html =~ "Copied 3 lines"

    {html, socket} = socket |> event("toggle_row", %{"id" => "g-1"}) |> render()
    refute html =~ "Copied"

    {html, socket} = socket |> event("export_done", %{"ok" => false, "lines" => 3}) |> render()
    assert html =~ "Copy failed"
    refute html =~ "HTTPS"

    {html, socket} =
      socket |> event("export_done", %{"ok" => false, "reason" => "no_clipboard"}) |> render()

    assert html =~ "Copy failed: the clipboard needs HTTPS or localhost"

    # as strings, as a hook may send them
    {html, socket} =
      socket |> event("export_done", %{"ok" => "true", "lines" => "1"}) |> render()

    assert html =~ "Copied 1 line"

    # a malformed payload does not crash the page
    {html, socket} = socket |> event("export_done", %{"lines" => 2}) |> render()
    assert html =~ "Copy failed"
    {html, _} = socket |> event("export_done", "junk") |> render()
    assert html =~ "Copy failed"
  end

  test "an entry sent again (a continuation) resets the rows", ctx do
    {_, socket} = ctx |> mount() |> render()
    again = %{new_entry(4, "boom\n  at line 1") | level: :error, node: ctx.node}
    {html, _} = socket |> info({:beamdash_logs, {:entries, [again]}}) |> render()

    # every row is sent again, from Logs.entries
    assert row_ids(html) == ["g-4", "g-1", "g-7"]
  end

  test "while paused new lines are counted, Resume shows them", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("pause") |> render()
    assert html =~ "Resume"

    {html, socket} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(100, "late")]}}) |> render()

    assert html =~ "+1 new"
    assert row_ids(html) == []

    {html, _} = socket |> event("resume") |> render()
    assert html =~ "Pause"
    refute html =~ "+1 new"
    assert row_ids(html) == ["g-4", "g-1", "g-7"]
  end

  test "a filter matching nothing says so, with Clear filter", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("filter", %{"q" => "nothing-like-this"}) |> render()

    assert html =~ "No lines match the filter"
    assert html =~ "0 of 7 lines"

    {html, _} = socket |> event("clear_filter") |> render()
    refute html =~ "No lines match the filter"
    assert html =~ "7 of 7 lines"
  end

  test "Clear empties the log", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, _} = socket |> event("clear") |> render()

    assert html =~ "0 of 0 lines"
    assert row_ids(html) == []
    assert Logs.entries(ctx.logs) == []
  end

  test "Previous container loads in the background, in its own rows", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("view", %{"view" => "previous"}) |> render()
    assert html =~ "Loading previous container…"

    assert_receive {:phoenix, :async_result, {:start, {_ref, nil, :previous, result}}}, 5_000
    {:noreply, socket} = LogsLive.handle_async(:previous, result, socket)
    {html, socket} = render(socket)

    refute html =~ "Loading previous container…"
    assert row_ids(html) == ["p-g-4", "p-g-1", "p-g-7"]
    assert html =~ "7 of 7 lines"

    # live lines do not show in the Previous view
    {html, socket} =
      socket |> info({:beamdash_logs, {:entries, [new_entry(8, "live")]}}) |> render()

    assert row_ids(html) == []

    {html, _} = socket |> event("view", %{"view" => "live"}) |> render()
    assert row_ids(html) == ["g-4", "g-1", "g-7", "g-8"]
  end

  test "a failing Previous container load shows the error", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "view", %{"view" => "previous"})
    {:noreply, socket} = LogsLive.handle_async(:previous, {:ok, {:error, {1, "no"}}}, socket)
    {html, _} = render(socket)

    assert html =~ "Could not load the previous container"
    assert row_ids(html) == []

    {:noreply, socket} = LogsLive.handle_async(:previous, {:exit, :boom}, socket)
    {html, _} = render(socket)
    assert html =~ "Could not load the previous container"
  end

  defp async_result(socket, key) do
    assert_receive {:phoenix, :async_result, {:start, {_ref, nil, ^key, result}}}, 5_000
    {:noreply, socket} = LogsLive.handle_async(key, result, socket)
    socket
  end

  # the <select> of one application's level, and its selected option
  defp app_level(html, app) do
    [_, select] =
      Regex.run(~r/<select[^>]*name="level"[^>]*data-app="#{app}"[^>]*>(.*?)<\/select>/s, html)

    [_, value] = Regex.run(~r/<option[^>]*value="([^"]*)"[^>]*selected/, select)
    value
  end

  test "App levels lists the node's applications and sets one", ctx do
    {html, socket} = ctx |> mount() |> render()
    refute html =~ "logs-app-levels"

    {html, socket} = socket |> event("toggle_app_levels") |> render()
    assert html =~ "Loading application levels…"

    {html, socket} = socket |> async_result(:app_levels) |> render()
    assert html =~ ~s(id="logs-app-levels")
    assert app_level(html, "kernel") == "default"
    assert app_level(html, "stdlib") == "default"
    assert html =~ "primary level"

    socket = event(socket, "set_app_level", %{"app" => "stdlib", "level" => "debug"})

    {html, socket} =
      socket |> async_result(:set_app_level) |> async_result(:app_levels) |> render()

    assert app_level(html, "stdlib") == "debug"
    assert html =~ "stdlib set to debug"
    assert [{:lists, :debug}] = :erpc.call(ctx.node, :logger, :get_module_level, [[:lists]])

    socket = event(socket, "set_app_level", %{"app" => "stdlib", "level" => "default"})

    {html, socket} =
      socket |> async_result(:set_app_level) |> async_result(:app_levels) |> render()

    assert app_level(html, "stdlib") == "default"
    assert [] = :erpc.call(ctx.node, :logger, :get_module_level, [[:lists]])

    {html, _} = socket |> event("toggle_app_levels") |> render()
    refute html =~ "logs-app-levels"
  end

  test "App levels ignores an application or level the node didn't list", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = socket |> event("toggle_app_levels") |> async_result(:app_levels)

    for params <- [
          %{"app" => "no_such_app_#{System.unique_integer([:positive])}", "level" => "debug"},
          %{"app" => "stdlib", "level" => "loud"},
          %{"app" => "stdlib"}
        ] do
      socket = event(socket, "set_app_level", params)
      refute_receive {:phoenix, :async_result, _}, 100
      {html, _} = render(socket)
      assert app_level(html, "stdlib") == "default"
    end
  end

  defp primary_level(html) do
    [_, select] =
      Regex.run(~r/<form[^>]*id="logs-primary-level".*?<select[^>]*>(.*?)<\/select>/s, html)

    [_, value] = Regex.run(~r/<option[^>]*value="([^"]*)"[^>]*selected/, select)
    value
  end

  test "App levels sets the node's primary level", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("toggle_app_levels") |> async_result(:app_levels) |> render()
    %{level: before} = :erpc.call(ctx.node, :logger, :get_primary_config, [])
    assert primary_level(html) == Atom.to_string(before)

    for params <- [%{"level" => "default"}, %{"level" => "loud"}, %{}] do
      _ = event(socket, "set_primary_level", params)
      refute_receive {:phoenix, :async_result, _}, 100
      assert %{level: ^before} = :erpc.call(ctx.node, :logger, :get_primary_config, [])
    end

    # the header's level, as a Direct stream reports it on attach
    socket = Phoenix.Component.assign(socket, info: %{socket.assigns.info | level: :notice})
    socket = event(socket, "set_primary_level", %{"level" => "debug"})

    {html, socket} =
      socket |> async_result(:set_primary_level) |> async_result(:app_levels) |> render()

    assert primary_level(html) == "debug"
    assert html =~ "Primary level set to debug"
    assert socket.assigns.info.level == :debug
    assert %{level: :debug} = :erpc.call(ctx.node, :logger, :get_primary_config, [])
  end

  test "App levels shows an error when the node can't be asked", ctx do
    {_, socket} = ctx |> mount() |> render()
    :ok = Target.disconnect(ctx.target)
    {html, _} = socket |> event("toggle_app_levels") |> async_result(:app_levels) |> render()
    assert html =~ "Could not read the application levels"
  end

  ## Tree

  # the labels of the tree rows shown, in order
  defp tree_labels(html) do
    Regex.scan(~r/<span class="tree-label[^"]*"[^>]*>\s*(.*?)\s*<\/span>/s, html)
    |> Enum.map(fn [_, label] -> label end)
  end

  defp template_for(nodes, id) do
    Enum.find_value(nodes, fn node ->
      if (node.kind == :template and node.sample) && node.sample.id == id,
        do: node,
        else: template_for(node.children, id)
    end)
  end

  defp tree_node(socket, label) do
    find = fn find, nodes ->
      Enum.find_value(nodes, fn n -> if n.label == label, do: n, else: find.(find, n.children) end)
    end

    find.(find, socket.assigns.tree.nodes)
  end

  test "the Tree tab arranges the lines by application, module and kind of line", ctx do
    {html, socket} = ctx |> mount() |> render()
    assert html =~ ~s(id="logs-tab-tree")
    refute html =~ ~s(id="logs-tree")

    socket = event(socket, "tab", %{"tab" => "tree"})

    # a line from a module of the node's stdlib, as the logger handler sends it
    line = %{
      id: 100,
      node: nil,
      at: ~U[2026-10-23 12:00:09Z],
      level: :error,
      pid: nil,
      where: "lists:seq/2",
      message: "bad range 10",
      meta: [],
      raw: "bad range 10"
    }

    socket = socket |> info({:beamdash_logs, {:entries, [line]}}) |> async_result(:tree_apps)
    {html, socket} = render(socket)

    assert html =~ ~s(id="logs-tree")
    refute html =~ ~s(id="rows-)
    assert html =~ "8 lines · 2 applications · 1 module · 4 kinds of line"
    # most problems first (no source: an error and 5 warnings), the first open
    assert tree_labels(html) == [
             "no source",
             "boom",
             "cache miss for key user:#",
             "hello",
             "stdlib"
           ]

    {html, socket} = socket |> event("tree_expand_all") |> render()
    assert Enum.take(tree_labels(html), -4) == ["lists", "seq/2", "no node", "bad range #"]

    {html, socket} = socket |> event("tree_collapse_all") |> render()
    assert tree_labels(html) == ["no source", "stdlib"]

    stdlib = tree_node(socket, "stdlib")
    {html, socket} = socket |> event("tree_toggle", %{"id" => stdlib.id}) |> render()
    assert tree_labels(html) == ["no source", "stdlib", "lists"]

    # the level and text filters apply to the tree
    {html, _} = socket |> event("filter", %{"q" => "boom"}) |> render()
    assert tree_labels(html) == ["no source"]
    assert html =~ "1 line · 1 application · 0 modules · 1 kind of line"
  end

  test "clicking a tree message lists its key=value fields, including a struct's", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "tab", %{"tab" => "tree"})

    json = Jason.encode!(%{"level" => "info", "text" => ~S|bid %{"campaign_id" => "298821"}|})

    lines = [
      new_entry(60, "state #st{count = 3,name = fixture}"),
      %{new_entry(61, json) | json_line?: true}
    ]

    socket = socket |> info({:beamdash_logs, {:entries, lines}}) |> async_result(:tree_apps)
    {_, socket} = socket |> event("tree_expand_all") |> render()

    node = tree_node(socket, "state #st{count = #,name = fixture}")
    {html, socket} = socket |> event("tree_detail", %{"id" => node.id}) |> render()
    assert html =~ ~s(phx-value-key="count")
    assert html =~ "<pre>3</pre>"
    assert html =~ ~s(phx-value-key="name")

    json_node = template_for(socket.assigns.tree.nodes, page_id(socket, 61))
    {html, _} = socket |> event("tree_detail", %{"id" => json_node.id}) |> render()
    assert html =~ ~s(phx-value-key="campaign_id")
    assert html =~ "298821"
  end

  test "regroup by checked fields adds a branch per value, and ungroup removes them", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "tab", %{"tab" => "tree"})

    lines = [
      new_entry(70, "state #st{count = 3,name = fixture}"),
      new_entry(71, "state #st{count = 4,name = fixture}")
    ]

    socket = socket |> info({:beamdash_logs, {:entries, lines}}) |> async_result(:tree_apps)
    {_, socket} = socket |> event("tree_expand_all") |> render()

    node = tree_node(socket, "state #st{count = #,name = fixture}")
    {_, socket} = socket |> event("tree_detail", %{"id" => node.id}) |> render()
    {_, socket} = socket |> event("tree_check", %{"key" => "count", "val" => "3"}) |> render()
    {_, socket} = socket |> event("tree_regroup") |> render()

    assert socket.assigns.tree_group_keys == ["count"]
    {html, socket} = socket |> event("tree_expand_all") |> render()
    labels = tree_labels(html)
    assert "count = 3" in labels
    assert "count = 4" in labels

    {html, socket} = socket |> event("tree_ungroup") |> render()
    assert socket.assigns.tree_group_keys == []
    refute "count = 3" in tree_labels(html)
  end

  test "unchecking a field and regrouping drops that field level from the tree", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "tab", %{"tab" => "tree"})

    lines = [
      new_entry(72, "state #st{campaign_id = 1,flight_id = 10}"),
      new_entry(73, "state #st{campaign_id = 1,flight_id = 11}"),
      new_entry(74, "state #st{campaign_id = 2,flight_id = 10}")
    ]

    socket = socket |> info({:beamdash_logs, {:entries, lines}}) |> async_result(:tree_apps)
    {_, socket} = socket |> event("tree_expand_all") |> render()

    node = tree_node(socket, "state #st{campaign_id = #,flight_id = #}")
    {_, socket} = socket |> event("tree_detail", %{"id" => node.id}) |> render()

    {_, socket} =
      socket |> event("tree_check", %{"key" => "campaign_id", "val" => "1"}) |> render()

    {_, socket} =
      socket |> event("tree_check", %{"key" => "flight_id", "val" => "10"}) |> render()

    {_, socket} = socket |> event("tree_regroup") |> render()
    {_, socket} = socket |> event("tree_expand_all") |> render()

    campaign = tree_node(socket, "campaign_id = 1")
    flight = Enum.find(campaign.children, &(&1.label == "flight_id = 10"))
    [template | _] = flight.children
    {html, socket} = socket |> event("tree_detail", %{"id" => template.id}) |> render()
    assert html =~ ~r/<input type="checkbox" checked[^>]*phx-value-key="flight_id"/

    {_, socket} =
      socket |> event("tree_check", %{"key" => "flight_id", "val" => "10"}) |> render()

    {_, socket} = socket |> event("tree_regroup") |> render()
    {html, socket} = socket |> event("tree_expand_all") |> render()
    refute Enum.any?(tree_labels(html), &String.starts_with?(&1, "flight_id"))
    assert "campaign_id = 1" in tree_labels(html)
    assert "campaign_id = 2" in tree_labels(html)

    campaign = tree_node(socket, "campaign_id = 1")
    [template | _] = campaign.children
    {html, socket} = socket |> event("tree_detail", %{"id" => template.id}) |> render()
    assert html =~ ~r/<input type="checkbox" checked[^>]*phx-value-key="campaign_id"/

    {_, socket} =
      socket |> event("tree_check", %{"key" => "campaign_id", "val" => "1"}) |> render()

    {_, socket} = socket |> event("tree_regroup") |> render()
    {html, _} = socket |> event("tree_expand_all") |> render()
    refute Enum.any?(tree_labels(html), &String.starts_with?(&1, "campaign_id"))
    assert Enum.any?(tree_labels(html), &String.starts_with?(&1, "state"))
  end

  test "opening another group's detail closes the open one and forgets its checks", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "tab", %{"tab" => "tree"})

    lines = [
      new_entry(72, "state #st{campaign_id = 1,flight_id = 10}"),
      new_entry(73, "state #st{campaign_id = 2,flight_id = 10}")
    ]

    socket = socket |> info({:beamdash_logs, {:entries, lines}}) |> async_result(:tree_apps)
    {_, socket} = socket |> event("tree_expand_all") |> render()

    template = tree_node(socket, "state #st{campaign_id = #,flight_id = #}")
    {_, socket} = socket |> event("tree_detail", %{"id" => template.id}) |> render()

    {_, socket} =
      socket |> event("tree_check", %{"key" => "campaign_id", "val" => "1"}) |> render()

    {_, socket} = socket |> event("tree_regroup") |> render()
    {_, socket} = socket |> event("tree_expand_all") |> render()

    [first_template | _] = tree_node(socket, "campaign_id = 1").children
    {_, socket} = socket |> event("tree_detail", %{"id" => first_template.id}) |> render()
    assert socket.assigns.tree_checked != []

    [second_template | _] = tree_node(socket, "campaign_id = 2").children
    {_, socket} = socket |> event("tree_detail", %{"id" => second_template.id}) |> render()

    assert socket.assigns.tree_detail == MapSet.new([second_template.id])
    refute {"campaign_id", "1"} in socket.assigns.tree_checked
  end

  test "regroup keeps a level a checked message has no value for", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "tab", %{"tab" => "tree"})

    lines = [
      new_entry(72, "state #st{campaign_id = 1,flight_id = 10}"),
      new_entry(73, "state #st{campaign_id = 1}")
    ]

    socket = socket |> info({:beamdash_logs, {:entries, lines}}) |> async_result(:tree_apps)
    {_, socket} = socket |> event("tree_expand_all") |> render()

    node = tree_node(socket, "state #st{campaign_id = #,flight_id = #}")
    {_, socket} = socket |> event("tree_detail", %{"id" => node.id}) |> render()

    {_, socket} =
      socket |> event("tree_check", %{"key" => "campaign_id", "val" => "1"}) |> render()

    {_, socket} =
      socket |> event("tree_check", %{"key" => "flight_id", "val" => "10"}) |> render()

    {_, socket} = socket |> event("tree_regroup") |> render()
    {_, socket} = socket |> event("tree_expand_all") |> render()

    campaign = tree_node(socket, "campaign_id = 1")
    none = Enum.find(campaign.children, &(&1.label == "flight_id = (none)"))
    [template | _] = none.children
    {_, socket} = socket |> event("tree_detail", %{"id" => template.id}) |> render()
    {_, socket} = socket |> event("tree_regroup") |> render()
    {html, _} = socket |> event("tree_expand_all") |> render()

    assert "flight_id = (none)" in tree_labels(html)
    assert "flight_id = 10" in tree_labels(html)
  end

  test "Lines on a tree row shows that row's lines on the Lines tab", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = socket |> event("tab", %{"tab" => "tree"}) |> async_result(:tree_apps)
    node = tree_node(socket, "cache miss for key user:#")

    {html, socket} = socket |> event("tree_show", %{"id" => node.id}) |> render()
    refute html =~ ~s(id="logs-tree")
    assert html =~ "tree: no source › cache miss for key user:#"
    assert html =~ "5 of 7 lines"
    assert messages(html) == ["cache miss for key user:5"]

    {html, _} = socket |> event("clear_scope") |> render()
    assert html =~ "7 of 7 lines"
    refute html =~ "tree: "
  end

  test "the Tree tab says when the node's applications can't be read", ctx do
    {_, socket} = ctx |> mount() |> render()
    :ok = Target.disconnect(ctx.target)
    socket = info(socket, {:beamdash_target, {:connected, ctx.node}})
    socket = socket |> event("tab", %{"tab" => "tree"}) |> async_result(:tree_apps)
    {html, _} = render(socket)
    assert html =~ "Could not read the node&#39;s applications"
    # the lines still show, by source
    assert "no source" in tree_labels(html)
  end

  ## Crashes

  test "the Crashes tab draws a crash's supervision chain, from the node", ctx do
    {_, socket} = ctx |> mount() |> render()
    {html, socket} = socket |> event("tab", %{"tab" => "crashes"}) |> render()
    assert html =~ ~s(id="logs-crashes")
    assert html =~ "No crashes in these lines."

    # an Elixir-style crash of a process the peer runs under kernel_sup:
    # the line names no supervisor, so the node is asked
    crash = fn id, pid ->
      %{
        id: id,
        node: nil,
        at: ~U[2026-10-23 12:00:09Z],
        level: :error,
        pid: pid,
        where: nil,
        message: "GenServer logger_sup terminating\n** (RuntimeError) boom\nState: nil",
        meta: [],
        raw: "GenServer logger_sup terminating"
      }
    end

    socket =
      socket
      |> info({:beamdash_logs, {:entries, [crash.(101, "<0.9.1>"), crash.(100, "<0.9.0>")]}})
      |> info(:rebuild_tree)
      |> async_result(:cascade_ancestors)

    {html, socket} = render(socket)
    assert html =~ "1 incident · 2 crashes"
    assert html =~ "2 crashes of 1 process"

    names =
      Regex.scan(~r/<span class="mono cascade-name[^"]*">\s*(.*?)\s*<\/span>/s, html)
      |> Enum.map(&List.last/1)

    assert names == ["kernel_sup", "logger_sup"]
    assert html =~ "crashed 2×"
    assert html =~ "(2 pids)"
    assert html =~ "(RuntimeError) boom"

    # a process's Lines: its crash lines
    [incident] = socket.assigns.cascades

    {html, socket} =
      socket
      |> event("crash_lines", %{"id" => incident.id, "name" => "logger_sup"})
      |> render()

    assert html =~ "crashes of logger_sup"
    assert html =~ "2 of 9 lines"

    # the incident's Lines: everything from 2 s before to 2 s after
    socket = event(socket, "tab", %{"tab" => "crashes"})
    {html, _} = socket |> event("crash_lines", %{"id" => incident.id}) |> render()
    assert html =~ "crashes 12:00:09–12:00:09"
    # 12:00:07..12:00:11: the fixture's lines at 07 and the two crashes
    assert html =~ "3 of 9 lines"
  end

  test "an answer about supervisors from an earlier node records nothing", ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = event(socket, "tab", %{"tab" => "crashes"})

    {:noreply, socket} =
      LogsLive.handle_async(
        :cascade_ancestors,
        {:ok, {:other@host, ["MyApp.Worker"], {:ok, []}}},
        socket
      )

    assert socket.assigns.cascade_known == %{}

    {:noreply, socket} =
      LogsLive.handle_async(:cascade_ancestors, {:ok, {ctx.node, ["W"], {:error, :x}}}, socket)

    assert socket.assigns.cascade_known == %{}
  end

  test "lines arriving on the Tree tab don't touch the hidden table; Clear drops a crash scope",
       ctx do
    {_, socket} = ctx |> mount() |> render()
    socket = socket |> event("tab", %{"tab" => "tree"}) |> async_result(:tree_apps)

    line = %{
      id: 100,
      node: nil,
      at: ~U[2026-10-23 12:00:09Z],
      level: :info,
      pid: nil,
      where: nil,
      message: "new line",
      meta: [],
      raw: "new line"
    }

    rendered = socket.assigns.rendered
    socket = info(socket, {:beamdash_logs, {:entries, [line]}})
    assert socket.assigns.rendered == rendered
    assert socket.assigns.total == 8

    {html, socket} = socket |> event("tab", %{"tab" => "lines"}) |> render()
    assert "new line" in messages(html)

    socket = assign_scope(socket, {:ids, "crashes of W", MapSet.new([4])})
    socket = info(socket, {:beamdash_logs, :cleared})
    assert socket.assigns.scope == nil
  end

  defp assign_scope(socket, scope),
    do: %{socket | assigns: Map.put(socket.assigns, :scope, scope)}
end
