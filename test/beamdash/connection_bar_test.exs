defmodule Beamdash.ConnectionBarTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias Beamdash.{Connections, LastConnection, Settings, Target}
  alias BeamdashWeb.Connection
  alias Beamdash.Test.Fixture

  @endpoint BeamdashWeb.Endpoint
  @tabs ~w(/ /system /nodes /load /apps /memory /logs /gc /trace /seq /profile /crashes /settings)

  setup do
    Target.disconnect()
    Connection.forget_kube_cache()
    previous_method = Settings.connection_method()
    :ok = Settings.put_connection_method(:direct)
    {peer, node} = Fixture.start_peer()

    on_exit(fn ->
      Target.disconnect()
      Fixture.stop_peer(peer)
      Settings.put_connection_method(previous_method)
    end)

    %{node: node}
  end

  test "every tab shows node, cookie and Connect while disconnected" do
    for path <- @tabs do
      html = build_conn() |> get(path) |> html_response(200)
      assert html =~ ~s(id="connect-form"), path
      assert html =~ ~s(name="cookie"), path
      refute html =~ "Disconnect", path
    end
  end

  defp socket do
    Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{})
    |> Phoenix.Component.assign(:conn, %{
      server: Target,
      selected_node: nil,
      kube_clusters: [],
      status: :disconnected,
      node: nil,
      info: nil,
      node_input: "",
      error: nil
    })
  end

  defp bar(socket) do
    assigns = %{active: :gc, syntax: :erlang, timezone: "Etc/UTC", conn: socket.assigns.conn}
    assigns |> BeamdashWeb.Layouts.header() |> rendered_to_string()
  end

  test "the menus show only with a connection" do
    base = Fixture.with_conn(%Phoenix.LiveView.Socket{}).assigns.conn

    disconnected = %{assigns: %{conn: %{base | status: :disconnected, node: nil}}}
    refute bar(disconnected) =~ ~s(id="main-nav")
    assert bar(disconnected) =~ ~s(id="connect-form")

    connected = %{assigns: %{conn: %{base | status: :connected, node: node()}}}
    assert bar(connected) =~ ~s(id="main-nav")
  end

  test "a Kubernetes connection shows its cluster, namespace and pod above the node" do
    html =
      bar(%{
        assigns: %{
          conn: %{
            status: :connected,
            node: :"app@app-1",
            info: nil,
            node_input: "app@app-1",
            error: nil,
            kube_target: %{cluster: "prod", namespace: "shop", pod: "app-1"}
          }
        }
      })

    assert html =~ "<strong>prod</strong>"
    assert html =~ "<strong>shop</strong>"
    assert html =~ "<strong>app-1</strong>"
    assert :binary.match(html, "<strong>prod</strong>") < :binary.match(html, "app@app-1")
  end

  test "a connected bar opens the connect panel only on request, with multiple connections allowed" do
    connected = fn multiple, panel ->
      conn =
        Map.merge(socket().assigns.conn, %{
          status: :connected,
          node: :"app@app-1",
          multiple: multiple,
          panel: panel
        })

      bar(%{assigns: %{conn: conn}})
    end

    html = connected.(true, false)
    refute html =~ ~s(class="connect-panel")
    assert html =~ "Add connection"

    html = connected.(true, true)
    assert html =~ ~s(class="connect-panel below")
    assert html =~ "Hide connect"
    assert html =~ ~s(aria-label="Close connect")

    html = connected.(false, false)
    refute html =~ ~s(class="connect-panel")
    refute html =~ "Add connection"
  end

  test "toggle_panel opens and closes the connect panel" do
    conn = Map.put(socket().assigns.conn, :panel, false)
    socket = Phoenix.Component.assign(socket(), :conn, conn)
    assert {:halt, socket} = Connection.handle_event("toggle_panel", %{}, socket)
    assert socket.assigns.conn.panel == true
    assert {:halt, socket} = Connection.handle_event("toggle_panel", %{}, socket)
    assert socket.assigns.conn.panel == false
  end

  test "a kubeconfig or container the page did not list is ignored" do
    conn =
      Map.merge(socket().assigns.conn, %{
        kube_clusters: [%{path: "/kube/prod", name: "prod"}],
        kube_cluster: "/kube/prod",
        kube_containers: ["app", "sidecar"],
        kube_container: "app"
      })

    socket = Phoenix.Component.assign(socket(), :conn, conn)

    assert {:halt, unchanged} =
             Connection.handle_event("select_kube_cluster", %{"cluster" => "/etc/passwd"}, socket)

    assert unchanged.assigns.conn.kube_cluster == "/kube/prod"

    container = "x\")||(@.name!=\""

    assert {:halt, unchanged} =
             Connection.handle_event(
               "select_kube_container",
               %{"namespace" => "shop", "pod" => "app-1", "container" => container},
               socket
             )

    assert unchanged.assigns.conn.kube_container == "app"
  end

  test "the Docker method lists the containers with a node, and a connected one shows its container" do
    nodes = [
      %{container: "pace-keeper-1", image: "pk:1", node: :"pk@pk-1.local"},
      %{container: "rtb-gateway", image: "gw:1", node: :"rtb-gateway@127.0.0.1"}
    ]

    conn =
      Map.merge(socket().assigns.conn, %{
        method: :docker,
        docker_nodes: nodes,
        docker_container: "rtb-gateway",
        docker_listing: false
      })

    html = bar(%{assigns: %{conn: conn}})
    assert html =~ ~s(id="connect-docker-form")
    assert html =~ "pace-keeper-1 · pk@pk-1.local"
    assert html =~ ~r/<option selected value="rtb-gateway"|<option value="rtb-gateway" selected/

    html = bar(%{assigns: %{conn: %{conn | docker_nodes: []}}})
    refute html =~ ~s(id="connect-docker-form")
    assert html =~ "No running container has an Erlang or Elixir node"

    html =
      bar(%{
        assigns: %{
          conn: %{
            status: :connected,
            node: :"pk@pk-1.local",
            info: nil,
            node_input: "",
            error: nil,
            docker_target: %{container: "pace-keeper-1"}
          }
        }
      })

    assert html =~ "<strong>pace-keeper-1</strong>"
  end

  test "a Docker container the page did not list is not connected to" do
    conn =
      Map.merge(socket().assigns.conn, %{
        connecting: nil,
        docker_nodes: [%{container: "pk-1", image: "pk:1", node: :"pk@pk-1"}],
        docker_container: "pk-1"
      })

    socket = Phoenix.Component.assign(socket(), :conn, conn)

    assert {:halt, unchanged} =
             Connection.handle_event("connect_docker", %{"container" => "--help"}, socket)

    assert unchanged.assigns.conn.connecting == nil

    assert {:halt, unchanged} =
             Connection.handle_event(
               "select_docker_container",
               %{"container" => "--help"},
               socket
             )

    assert unchanged.assigns.conn.docker_container == "pk-1"
  end

  test "a failed Docker listing shows its error, not an empty list" do
    conn = Map.merge(socket().assigns.conn, %{docker_ref: make_ref(), docker_listing: true})
    socket = Phoenix.Component.assign(socket(), :conn, conn)

    failed =
      {:beamdash_docker_listed, conn.docker_ref, {:error, {:docker_failed, {1, "no daemon"}}}}

    assert {:halt, socket} = Connection.handle_info(failed, socket)
    assert socket.assigns.conn.docker_nodes == nil
    assert socket.assigns.conn.docker_listing == false
    assert socket.assigns.conn.error =~ "no daemon"
  end

  test "Refresh clears an earlier Docker listing error and lists again" do
    conn = Map.merge(socket().assigns.conn, %{method: :docker, error: "old failure"})
    socket = Phoenix.Component.assign(socket(), :conn, conn)

    assert {:halt, socket} = Connection.handle_event("list_docker", %{}, socket)
    assert socket.assigns.conn.error == nil
    assert socket.assigns.conn.docker_listing == true
    assert is_reference(socket.assigns.conn.docker_ref)
  end

  test "a Docker listing that is not the latest one is dropped" do
    conn = Map.merge(socket().assigns.conn, %{docker_ref: make_ref(), docker_nodes: nil})
    socket = Phoenix.Component.assign(socket(), :conn, conn)

    stale =
      {:beamdash_docker_listed, make_ref(), {:ok, [%{container: "x", image: "", node: :x@y}]}}

    assert {:halt, socket} = Connection.handle_info(stale, socket)
    assert socket.assigns.conn.docker_nodes == nil

    latest =
      {:beamdash_docker_listed, conn.docker_ref,
       {:ok, [%{container: "x", image: "", node: :x@y}]}}

    assert {:halt, socket} = Connection.handle_info(latest, socket)
    assert [%{container: "x"}] = socket.assigns.conn.docker_nodes
    assert socket.assigns.conn.docker_container == "x"
  end

  test "the filter hides the connections that are not selected, and Show all lifts it" do
    connections = [
      %{server: Target, node: :api@a, status: :connected, identity: nil},
      %{server: :second, node: :db@b, status: :connected, identity: nil}
    ]

    conn =
      Map.merge(socket().assigns.conn, %{
        status: :connected,
        node: :api@a,
        multiple: true,
        connections: connections
      })

    html = bar(%{assigns: %{conn: conn}})
    assert html =~ "<strong>db@b</strong>"
    assert html =~ "Show selected only"

    html = bar(%{assigns: %{conn: Map.put(conn, :only_selected, true)}})
    refute html =~ "<strong>db@b</strong>"
    assert html =~ "<strong>api@a</strong>"
    assert html =~ "Show all"

    socket = Phoenix.Component.assign(socket(), :conn, Map.put(conn, :only_selected, true))
    assert {:halt, socket} = Connection.handle_event("toggle_only_selected", %{}, socket)
    assert socket.assigns.conn.only_selected == false
  end

  test "the filter choice is kept when another page mounts" do
    on_exit(fn -> :persistent_term.erase({Connection, :only_selected}) end)

    socket =
      Phoenix.Component.assign(
        socket(),
        :conn,
        Map.put(socket().assigns.conn, :only_selected, false)
      )

    assert {:halt, socket} = Connection.handle_event("toggle_only_selected", %{}, socket)
    assert socket.assigns.conn.only_selected == true

    mounted = %Phoenix.LiveView.Socket{
      transport_pid: self(),
      private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
    }

    # no connection on this mount, so the page redirects to the root; the filter is still read
    {:halt, mounted} = Connection.on_mount(:default, %{}, %{}, Fixture.with_conn(mounted))
    assert {:redirect, %{to: "/"}} = mounted.redirected
    assert mounted.assigns.conn.only_selected == true
  end

  test "Settings and the root stay on a connected mount with no connection" do
    for view <- [BeamdashWeb.SettingsLive, BeamdashWeb.SystemLive] do
      mounted =
        Fixture.with_conn(%Phoenix.LiveView.Socket{
          transport_pid: self(),
          view: view,
          private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
        })

      assert {:cont, _} = Connection.on_mount(:default, %{}, %{}, mounted)
    end
  end

  test "the connected nodes are links to select one, with this session's node marked" do
    connected = %{status: :connected, node: :api@a, info: nil, node_input: "", error: nil}

    html =
      bar(%{
        assigns: %{
          conn:
            Map.merge(connected, %{
              server: :second,
              connections: [
                %{
                  server: Target,
                  node: :api@a,
                  status: :connected,
                  reconnecting: nil,
                  identity: nil
                },
                %{
                  server: :second,
                  node: :worker@b,
                  status: :connected,
                  reconnecting: nil,
                  identity: nil
                }
              ]
            })
        }
      })

    refute html =~ ~s(id="node-selector")
    refute html =~ "<select"
    assert html =~ ~s(href="/connections/select?node=worker%40b")
    assert html =~ ~s(href="/connections/select?node=api%40a")
    assert html =~ ~s(class="connected-node selected")
    assert html =~ ~s(aria-current="true")
  end

  test "the connected node list stays when this session's own node is no longer connected" do
    conn =
      Map.merge(socket().assigns.conn, %{
        server: :second,
        connections: [
          %{
            server: Target,
            node: :api@a,
            status: :disconnected,
            reconnecting: nil,
            identity: nil
          },
          %{
            server: :second,
            node: :worker@b,
            status: :connected,
            reconnecting: nil,
            identity: nil
          }
        ]
      })

    assert bar(%{assigns: %{conn: conn}}) =~ ~s(id="connected-nodes")
  end

  test "the connected node list is absent with one connection" do
    html =
      bar(%{
        assigns: %{
          conn: %{
            status: :connected,
            node: :api@a,
            server: Target,
            info: nil,
            node_input: "",
            error: nil,
            connections: [%{server: Target, node: :api@a, status: :connected, reconnecting: nil}]
          }
        }
      })

    refute html =~ ~s(id="connected-nodes")
  end

  test "with several connections, each connected node has its own Disconnect" do
    html =
      bar(%{
        assigns: %{
          conn: %{
            status: :connected,
            node: :api@a,
            server: :second,
            info: nil,
            node_input: "",
            error: nil,
            connections: [
              %{
                server: Target,
                node: :api@a,
                status: :connected,
                reconnecting: nil,
                identity: nil
              },
              %{
                server: :second,
                node: :worker@b,
                status: :connected,
                reconnecting: nil,
                identity: {:direct, "worker"}
              }
            ]
          }
        }
      })

    assert html =~ ~s(id="connected-nodes")
    assert html =~ ~s(phx-value-server="#{Connections.key(Target)}")
    assert html =~ ~s(phx-value-server="#{Connections.key(:second)}")
    refute html =~ ~s(phx-click="disconnect" class="secondary")
  end

  test "each connected node's cluster, namespace and pod are grouped with its own Disconnect" do
    html =
      bar(%{
        assigns: %{
          conn: %{
            status: :connected,
            node: :api@a,
            server: :second,
            info: nil,
            node_input: "",
            error: nil,
            connections: [
              %{
                server: Target,
                node: :api@a,
                status: :connected,
                reconnecting: nil,
                identity: {:kubectl, "repo"},
                kube_target: %{cluster: "prod", namespace: "shop", pod: "api-1"}
              },
              %{
                server: :second,
                node: :worker@b,
                status: :connected,
                reconnecting: nil,
                identity: {:direct, "worker"},
                kube_target: nil
              }
            ]
          }
        }
      })

    assert html =~
             ~r/<a href="[^"]*" class="connected-label connected-select".*?<strong>prod<\/strong>.*?phx-value-server="#{Connections.key(Target)}".*?<\/li>/s

    assert length(Regex.scan(~r/class="kube-target"/, html)) == 1
    assert html =~ ~r/<span class="connected-name">\s*<span class="kube-target">/
  end

  describe "several connections, disconnected one by one" do
    setup do
      previous_method = Settings.connection_method()
      :ok = Settings.put_connection_method(:direct)
      :ok = Settings.put_multiple_connections(true)

      on_exit(fn ->
        for %{server: server} <- Connections.list(),
            server != Target,
            do: Connections.remove(server)

        Target.disconnect()
        Settings.put_multiple_connections(false)
        Settings.put_connection_method(previous_method)
      end)

      :ok
    end

    test "a node's Disconnect ends only that node, and the page stays on the session's node" do
      {_peer1, node1} = Fixture.start_peer()
      {_peer2, node2} = Fixture.start_peer()
      {:ok, _} = Target.connect(Atom.to_string(node1), Fixture.cookie())
      extra = Connections.target_for_connect()
      {:ok, _} = Target.connect(Atom.to_string(node2), Fixture.cookie(), extra)

      conn =
        Map.merge(socket().assigns.conn, %{
          status: :connected,
          node: node1,
          connections: Connections.list()
        })

      s = Phoenix.Component.assign(socket(), :conn, conn)

      assert {:halt, s} =
               Connection.handle_event("disconnect", %{"node" => Atom.to_string(node2)}, s)

      assert s.assigns.conn.status == :connected
      assert Target.status().node == node1
      assert Enum.map(Connections.connected(), & &1.node) == [node1]
      refute bar(s) =~ "connected-nodes"
      refute bar(s) =~ Atom.to_string(node2)
    end

    test "a row is disconnected by its key, the session's node stays" do
      {_peer1, node1} = Fixture.start_peer()
      {_peer2, node2} = Fixture.start_peer()
      {:ok, _} = Target.connect(Atom.to_string(node1), Fixture.cookie())
      extra = Connections.target_for_connect()
      {:ok, _} = Target.connect(Atom.to_string(node2), Fixture.cookie(), extra)

      conn =
        Map.merge(socket().assigns.conn, %{
          status: :connected,
          node: node1,
          connections: Connections.list()
        })

      s = Phoenix.Component.assign(socket(), :conn, conn)
      assert {:halt, _} = Connection.handle_event("disconnect", %{"server" => "unknown"}, s)
      assert Enum.any?(Connections.list(), &(&1.server == extra))

      assert {:halt, _} =
               Connection.handle_event(
                 "disconnect",
                 %{"server" => Connections.key(extra)},
                 s
               )

      refute Enum.any?(Connections.list(), &(&1.server == extra))
      assert Target.status().node == node1
    end

    test "a reconnecting row with no node keeps the application it was connected to" do
      {_peer1, node1} = Fixture.start_peer()
      {peer2, node2} = Fixture.start_peer()
      {:ok, _} = Target.connect(Atom.to_string(node1), Fixture.cookie())
      extra = Connections.target_for_connect()
      {:ok, _} = Target.connect(Atom.to_string(node2), Fixture.cookie(), extra)
      identity = {:direct, Connections.node_app(Atom.to_string(node2))}
      Connections.record_application(extra, identity)

      Settings.put_auto_reconnect(true)
      on_exit(fn -> Settings.put_auto_reconnect(false) end)
      Fixture.stop_peer(peer2)

      eventually(fn -> Target.reconnecting(extra) != nil end)

      assert %{node: nil, status: :disconnected, identity: ^identity} =
               Enum.find(Connections.list(), &(&1.server == extra))
    end
  end

  test "a Kubernetes source gives its cluster name, namespace and pod" do
    clusters = [%{name: "prod", path: "/kube/prod.yaml"}]
    source = {:kubectl, %{kubeconfig: "/kube/prod.yaml", namespace: "shop", pod: "app-1"}}

    assert Connection.kube_target(source, clusters) ==
             %{cluster: "prod", namespace: "shop", pod: "app-1"}

    assert Connection.kube_target(source, []) ==
             %{cluster: "prod", namespace: "shop", pod: "app-1"}

    assert Connection.kube_target(:direct, clusters) == nil
  end

  test "header refreshes run outside the page and ignore stale replies", %{node: node} do
    {:ok, _} = Target.connect(Atom.to_string(node), Fixture.cookie())
    s = socket()
    s = Phoenix.Component.assign(s, :conn, %{s.assigns.conn | status: :connected, node: node})
    assert {:halt, pending} = Connection.handle_info(:beamdash_conn_tick, s)
    ref = pending.assigns.conn.info_ref
    assert is_reference(ref)
    assert pending.assigns.conn.info == nil
    assert {:halt, second} = Connection.handle_info(:beamdash_conn_tick, pending)
    assert second.assigns.conn.info_ref == ref

    assert {:halt, ^pending} =
             Connection.handle_info(
               {:beamdash_conn_info, make_ref(), {:ok, %{node: node}}},
               pending
             )

    assert_receive {:beamdash_conn_info, ^ref, {:ok, %{node: ^node}}} = reply, 2000
    assert {:halt, ready} = Connection.handle_info(reply, pending)
    assert ready.assigns.conn.info_ref == nil
    assert ready.assigns.conn.info.process_count > 0

    assert {:halt, pending} = Connection.handle_info(:beamdash_conn_tick, ready)

    assert {:halt, failed} =
             Connection.handle_info(
               {:beamdash_conn_info, pending.assigns.conn.info_ref, {:error, :timeout}},
               pending
             )

    assert failed.assigns.conn.info_ref == nil
    assert failed.assigns.conn.info == ready.assigns.conn.info
  end

  test "Connect, node info, then Disconnect, as the bar shows them", %{node: node} do
    :ok = Target.subscribe()

    {:halt, s} =
      Connection.handle_event(
        "connect",
        %{"node" => Atom.to_string(node), "cookie" => Fixture.cookie()},
        socket()
      )

    assert s.assigns.conn.status == :connected
    html = bar(s)
    assert html =~ Atom.to_string(node)
    assert html =~ "Disconnect"
    assert html =~ ~r/OTP \d+/
    assert html =~ ~r/[\d,]+ processes/
    assert html =~ "memory"
    refute html =~ ~s(id="connect-form")

    # the page still hears the event; the hook keeps the info current
    assert_receive {:beamdash_target, {:connected, ^node}} = event
    assert {:cont, s} = Connection.handle_info(event, s)
    assert {:halt, s} = Connection.handle_info(:beamdash_conn_tick, s)
    assert s.assigns.conn.info.process_count > 0

    s = %{s | view: BeamdashWeb.HomeLive, redirected: nil}
    {:halt, s} = Connection.handle_event("disconnect", %{}, s)
    assert s.redirected == {:live, :redirect, %{kind: :push, to: "/"}}
    html = bar(s)
    assert html =~ ~s(id="connect-form")
    # the node typed last is offered again
    assert html =~ ~s(value="#{node}")
    refute html =~ "Disconnect"
  end

  test "a tick that finds every connection gone leaves the page for the root", %{node: node} do
    {:halt, s} =
      Connection.handle_event(
        "connect",
        %{"node" => Atom.to_string(node), "cookie" => Fixture.cookie()},
        socket()
      )

    s = %{s | view: BeamdashWeb.HomeLive, redirected: nil}

    # the node goes away, and the page's disconnect message is never handled
    :ok = Target.disconnect()
    assert {:halt, s} = Connection.handle_info(:beamdash_conn_tick, s)
    assert s.redirected == {:live, :redirect, %{kind: :push, to: "/"}}
  end

  test "a page that never had a connection stays put when the tick runs" do
    s = %{socket() | view: BeamdashWeb.SettingsLive, redirected: nil}
    assert {:halt, s} = Connection.handle_info(:beamdash_conn_tick, s)
    assert s.redirected == nil
  end

  test "a page opened with no connection goes to the root on the tick once it is not reconnecting" do
    s = %{socket() | view: BeamdashWeb.HomeLive, redirected: nil}

    s =
      Phoenix.Component.assign(
        s,
        :conn,
        Map.merge(s.assigns.conn, %{status: :disconnected, node: nil})
      )

    assert {:halt, s} = Connection.handle_info(:beamdash_conn_tick, s)
    assert {:live, :redirect, %{kind: :push, to: "/"}} = s.redirected
  end

  test "connecting from the bar selects the node and returns to the System tab", %{node: node} do
    params = %{"node" => Atom.to_string(node), "cookie" => Fixture.cookie()}

    {:halt, s} = Connection.handle_event("connect", params, socket())
    assert s.assigns.conn.status == :connected
    assert {:redirect, %{to: to}} = s.redirected
    assert %URI{path: "/connections/select", query: query} = URI.parse(to)
    assert URI.decode_query(query) == %{"node" => Atom.to_string(node), "return_to" => "/system"}

    :ok = Target.disconnect()
    on_system = %{socket() | view: BeamdashWeb.SystemLive}
    {:halt, s} = Connection.handle_event("connect", params, on_system)
    assert s.assigns.conn.status == :connected
    assert {:redirect, %{to: _}} = s.redirected

    # a failed connect stays put
    {:halt, s} =
      Connection.handle_event("connect", %{"node" => "nobody@nowhere", "cookie" => "x"}, socket())

    assert s.redirected == nil
  end

  test "another tab's disconnect, or a lost node, updates the bar", %{node: node} do
    {:ok, _} = Target.connect(Atom.to_string(node), Fixture.cookie())

    s =
      socket()
      |> Phoenix.Component.assign(:conn, %{socket().assigns.conn | status: :connected, node: node})

    :ok = Target.disconnect()

    assert {:halt, s2} =
             Connection.handle_info({:beamdash_target_event, {:disconnected, :user}}, s)

    assert s2.assigns.conn.status == :disconnected
    assert s2.redirected == {:live, :redirect, %{kind: :push, to: "/"}}
    assert s2.assigns.conn.error == nil

    assert {:halt, s3} =
             Connection.handle_info({:beamdash_target_event, {:disconnected, :nodedown}}, s)

    assert bar(s3) =~ "Lost the connection to #{node}"
    assert s3.redirected == {:live, :redirect, %{kind: :push, to: "/"}}
  end

  test "disconnect on the root stays there and switching nodes does not redirect" do
    root = %{socket() | view: BeamdashWeb.SystemLive}

    assert {:halt, root} =
             Connection.handle_info({:beamdash_target_event, {:disconnected, :user}}, root)

    assert root.redirected == nil

    other = %{socket() | view: BeamdashWeb.MemoryLive}

    assert {:halt, other} =
             Connection.handle_info({:beamdash_target_event, {:disconnected, :reconnect}}, other)

    assert other.redirected == nil
  end

  test "a lost connection being tried again shows in the bar, with Stop" do
    next_at = ~U[2026-10-26 12:00:05Z]

    conn =
      Map.put(socket().assigns.conn, :reconnecting, %{
        node: :"kv1@127.0.0.1",
        attempt: 3,
        error: :connect_failed,
        next_at: next_at
      })

    html = bar(Phoenix.Component.assign(socket(), :conn, conn))
    assert html =~ ~s(class="reconnecting")
    assert html =~ ~r/Reconnecting to <strong>kv1@127.0.0.1<\/strong>\s*· try 3 at 12:00:05 UTC/
    assert html =~ "last try: Could not connect."
    assert html =~ ~s(phx-click="stop_reconnect")

    {:halt, s} = Connection.handle_event("stop_reconnect", %{}, socket())
    assert s.assigns.conn.reconnecting == nil
    refute bar(s) =~ ~s(class="reconnecting")
  end

  test "a failed connect shows the error in the bar" do
    {:halt, s} =
      Connection.handle_event("connect", %{"node" => "nobody@nowhere", "cookie" => "x"}, socket())

    assert s.assigns.conn.status == :disconnected
    html = bar(s)
    assert html =~ ~s(class="error conn-error")
    assert html =~ ~s(id="connect-form")
    assert html =~ ~s(value="nobody@nowhere")
  end

  test "a connect on another server fills its own bar line and leaves the session's slot alone" do
    s = mounted_bar()
    other = self()
    step = %{label: "Reading the node name and cookie from the pod", command: "kubectl get pod"}

    {:halt, s} = Connection.handle_info({:beamdash_connecting, other, step}, s)
    assert s.assigns.conn.connecting == nil

    assert %{^other => %{label: "Reading the node name and cookie from the pod"}} =
             s.assigns.conn.connecting_others

    {:halt, s} = Connection.handle_info({:beamdash_connecting, other, nil}, s)
    assert s.assigns.conn.connecting_others == %{}
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(20)
        eventually(fun, tries - 1)
    end
  end

  defp mounted_bar do
    socket =
      Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
      })

    {:cont, s} = Connection.on_mount(:default, %{}, %{}, socket)
    s
  end

  test "connection method selection survives settings reload and restores on mount" do
    dir = Path.join(System.tmp_dir!(), "beamdash-method-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:beamdash, :settings_file)
    Application.put_env(:beamdash, :settings_file, Path.join(dir, "settings.json"))
    Settings.reload()

    on_exit(fn ->
      Application.put_env(:beamdash, :settings_file, previous)
      Settings.reload()
      File.rm_rf!(dir)
    end)

    assert mounted_bar().assigns.conn.method == :direct

    {:halt, selected} =
      Connection.handle_event("set_conn_method", %{"method" => "kubectl"}, mounted_bar())

    assert selected.assigns.conn.method == :kubectl

    assert %{"connection_method" => "kubectl"} =
             dir |> Path.join("settings.json") |> File.read!() |> Jason.decode!()

    Settings.reload()
    assert mounted_bar().assigns.conn.method == :kubectl
    {:halt, _} = Connection.handle_event("set_conn_method", %{"method" => "direct"}, selected)
    Settings.reload()
    assert mounted_bar().assigns.conn.method == :direct
    File.write!(Path.join(dir, "settings.json"), ~s({"connection_method":"invalid"}))
    Settings.reload()
    assert mounted_bar().assigns.conn.method == :direct
  end

  defp on_saved_tab(socket) do
    Phoenix.Component.assign(
      socket,
      :conn,
      Map.merge(socket.assigns.conn, %{saved: LastConnection.list(), method: :saved})
    )
  end

  test "checked saved connections are kept and restored after a restart" do
    :ok = LastConnection.forget()
    :ok = LastConnection.put(%{"kind" => "node", "node" => "api@web-1", "cookie" => ""})
    :ok = LastConnection.put(%{"kind" => "node", "node" => "api@web-2", "cookie" => ""})
    [%{"id" => second}, %{"id" => first}] = LastConnection.list()

    {:halt, _} =
      Connection.handle_event("saved_selection", %{"ids" => [first]}, socket())

    :ok = LastConnection.reload()
    assert mounted_bar().assigns.conn.selected == [first]
    refute second in mounted_bar().assigns.conn.selected
  end

  test "a connection that worked is offered again, also after a restart", %{node: node} do
    :ok = LastConnection.forget()
    :ok = Connection.forget_typed()
    path = LastConnection.path()
    assert mounted_bar().assigns.conn.node_input == ""

    {:halt, _} =
      Connection.handle_event(
        "connect",
        %{"node" => " #{node} ", "cookie" => Fixture.cookie()},
        socket()
      )

    assert [%{"kind" => "node", "node" => node_text, "cookie" => cookie}] = LastConnection.list()
    assert node_text == Atom.to_string(node)
    assert cookie == Fixture.cookie()
    # owner-only: the cookie gives full control of the node
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert File.stat!(Path.dirname(path)).mode |> Bitwise.band(0o777) == 0o700

    :ok = Target.disconnect()
    # a restart: only the file is left
    :ok = LastConnection.reload()
    s = mounted_bar()
    assert s.assigns.conn.node_input == Atom.to_string(node)
    assert s.assigns.conn.cookie_input == Fixture.cookie()
    html = bar(s)
    assert bar(on_saved_tab(s)) =~ ~s(id="saved-connections")
    assert html =~ ~s(value="#{node}")
    assert html =~ ~s(value="#{Fixture.cookie()}")

    # a failed attempt is shown in its form but does not replace what is saved
    {:halt, failed} =
      Connection.handle_event("connect", %{"node" => "nobody@nowhere", "cookie" => "x"}, s)

    assert failed.assigns.conn.cookie_input == "x"
    :ok = LastConnection.reload()
    assert [%{"node" => saved_node}] = LastConnection.list()
    assert saved_node == Atom.to_string(node)
  end

  test "a saved connection is connected from the bar with one click", %{node: node} do
    :ok = LastConnection.forget()

    :ok =
      LastConnection.put(%{
        "kind" => "node",
        "node" => Atom.to_string(node),
        "cookie" => Fixture.cookie()
      })

    [%{"id" => id}] = LastConnection.list()
    :ok = Target.disconnect()

    {:halt, _} = Connection.handle_event("connect_saved", %{"id" => id}, on_saved_tab(socket()))

    assert %{status: :connected, node: ^node} = Target.status()
  end

  test "a saved connection is deleted from the bar", %{node: node} do
    :ok = LastConnection.forget()
    :ok = LastConnection.put(%{"kind" => "node", "node" => Atom.to_string(node), "cookie" => ""})
    [%{"id" => id}] = LastConnection.list()
    s = on_saved_tab(socket())
    assert bar(s) =~ ~s[aria-label="Delete #{node} (direct)"]
    assert bar(s) =~ ~s(<span class="saved-name">#{node}</span>)
    assert bar(s) =~ ~s(class="icon-btn delete-saved")

    {:halt, after_delete} = Connection.handle_event("forget_saved", %{"id" => id}, s)

    assert after_delete.assigns.conn.saved == []
    assert LastConnection.list() == []
    assert bar(after_delete) =~ "No saved connections yet"
  end

  test "a saved connection that is already connected is not offered again", %{node: node} do
    :ok = LastConnection.forget()
    :ok = LastConnection.put(%{"kind" => "node", "node" => "spare@elsewhere", "cookie" => ""})
    :ok = LastConnection.put(%{"kind" => "node", "node" => Atom.to_string(node), "cookie" => ""})

    s = on_saved_tab(socket())

    s =
      Phoenix.Component.assign(
        s,
        :conn,
        Map.put(s.assigns.conn, :connections, [%{node: node, status: :connected}])
      )

    html = bar(s)
    assert html =~ ~s(<span class="saved-name">spare@elsewhere</span>)
    refute html =~ ~s(<span class="saved-name">#{node}</span>)

    s = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :connections, []))
    assert bar(s) =~ ~s(<span class="saved-name">#{node}</span>)
  end

  test "a saved Kubernetes connection shows its pod with the cluster, namespace and container" do
    :ok = LastConnection.forget()

    :ok =
      LastConnection.put(%{
        "kind" => "kubectl",
        "node" => "app@app-1",
        "cookie" => "",
        "kubeconfig" => "/kube/prod.yaml",
        "namespace" => "shop",
        "pod" => "app-1",
        "container" => "app",
        "binary" => ""
      })

    html = bar(on_saved_tab(socket()))
    assert html =~ ~s(<span class="saved-name">app-1</span>)
    assert html =~ ~s(<span class="saved-meta">prod · shop · app</span>)
    assert html =~ ~s[aria-label="Delete app-1 (prod · shop · app)"]
  end

  test "saved connections are grouped by application, the most recent group first" do
    :ok = LastConnection.forget()
    :ok = LastConnection.put(%{"kind" => "node", "node" => "api@a", "cookie" => ""})

    :ok =
      LastConnection.put(%{
        "kind" => "kubectl",
        "node" => "worker@w-1",
        "cookie" => "",
        "kubeconfig" => "/kube/prod.yaml",
        "namespace" => "shop",
        "pod" => "w-1",
        "container" => "",
        "binary" => "",
        "app" => "worker"
      })

    :ok = LastConnection.put(%{"kind" => "node", "node" => "api@b", "cookie" => ""})

    html = bar(on_saved_tab(socket()))

    assert length(Regex.scan(~r/class="saved-app muted small"/, html)) == 2
    assert length(Regex.scan(~r/class="saved-group-list"/, html)) == 2
    assert [{api_at, _}] = Regex.run(~r/>\s*api\s*<\/h3>/, html, return: :index)
    assert [{worker_at, _}] = Regex.run(~r/>\s*worker\s*<\/h3>/, html, return: :index)
    assert api_at < worker_at
    assert length(Regex.scan(~r/class="saved-connection"/, html)) == 3
  end

  test "the Saved tab is chosen like Direct and Kubernetes, and kept for the next page", %{
    node: node
  } do
    :ok = LastConnection.forget()
    :ok = LastConnection.put(%{"kind" => "node", "node" => Atom.to_string(node), "cookie" => ""})
    on_exit(fn -> Settings.put_connection_method(:direct) end)

    {:halt, s} = Connection.handle_event("set_conn_method", %{"method" => "saved"}, socket())
    assert s.assigns.conn.method == :saved
    assert Settings.connection_method() == :saved
    assert bar(on_saved_tab(s)) =~ ~s(id="saved-connections")
    refute bar(s) =~ ~s(id="connect-form")

    assert mounted_bar().assigns.conn.method == :saved
  end

  test "saving again moves a connection to the front, and only ten are kept" do
    :ok = LastConnection.forget()

    for i <- 1..12 do
      :ok = LastConnection.put(%{"kind" => "node", "node" => "app#{i}@host", "cookie" => ""})
    end

    assert length(LastConnection.list()) == 10
    assert hd(LastConnection.list())["node"] == "app12@host"

    :ok = LastConnection.put(%{"kind" => "node", "node" => "app5@host", "cookie" => "new"})

    assert length(LastConnection.list()) == 10
    assert %{"node" => "app5@host", "cookie" => "new"} = hd(LastConnection.list())
    assert Enum.count(LastConnection.list(), &(&1["node"] == "app5@host")) == 1
  end

  test "a file from before the list, with one node and cookie, is read as one connection" do
    path = LastConnection.path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(%{"node" => "old@host", "cookie" => "old"}))
    :ok = LastConnection.reload()

    assert [%{"kind" => "node", "node" => "old@host", "cookie" => "old"}] =
             LastConnection.list()
  end

  test "Forget all in Settings empties the saved connections and this page's form", %{
    node: node
  } do
    :ok = LastConnection.forget()

    :ok =
      LastConnection.put(%{
        "kind" => "node",
        "node" => Atom.to_string(node),
        "cookie" => Fixture.cookie()
      })

    path = LastConnection.path()

    view = BeamdashWeb.SettingsLive
    {:ok, settings} = view.mount(%{}, %{}, socket())
    settings = Phoenix.Component.assign(settings, syntax: :erlang)
    html = view.render(settings.assigns) |> rendered_to_string()
    assert html =~ ~s(id="forget-connection")
    refute html =~ Fixture.cookie()

    {:noreply, settings} = view.handle_event("forget_connection", %{}, settings)
    assert settings.assigns.conn.node_input == ""
    assert settings.assigns.conn.cookie_input == ""
    refute File.exists?(path)
    assert view.render(settings.assigns) |> rendered_to_string() =~ "Nothing saved yet"
    :ok = LastConnection.reload()
    assert LastConnection.list() == []
  end

  test "a connection saved before the renames to beamdash is still found" do
    default = Path.join(:filename.basedir(:user_config, "beamdash"), "last_connection.json")
    old = &Path.join(:filename.basedir(:user_config, &1), "last_connection.json")
    assert LastConnection.legacy_paths(default) == [old.("exberly"), old.("elixberly")]
    assert LastConnection.legacy_paths("/somewhere/else.json") == []
  end

  test "remembering can be turned off in the configuration", %{node: node} do
    previous = Application.get_env(:beamdash, :last_connection_file)
    on_exit(fn -> Application.put_env(:beamdash, :last_connection_file, previous) end)
    :ok = LastConnection.forget()
    file = LastConnection.path()
    Application.put_env(:beamdash, :last_connection_file, false)
    :ok = LastConnection.reload()

    {:halt, _} =
      Connection.handle_event(
        "connect",
        %{"node" => Atom.to_string(node), "cookie" => ""},
        socket()
      )

    refute File.exists?(file)
    :ok = LastConnection.reload()
    assert LastConnection.list() == []
  end

  test "the kubectl method is labelled Kubernetes when kubectl was found at startup" do
    previous = Application.get_env(:beamdash, :has_k8s)
    on_exit(fn -> Application.put_env(:beamdash, :has_k8s, previous) end)

    kubectl_button = ~r/phx-value-method="kubectl"\s*>\s*(\w+)\s*</

    Application.put_env(:beamdash, :has_k8s, true)
    assert [_, "Kubernetes"] = Regex.run(kubectl_button, bar(socket()))

    Application.put_env(:beamdash, :has_k8s, false)
    assert [_, "kubectl"] = Regex.run(kubectl_button, bar(socket()))
  end

  test "the namespace field suggests the namespaces found in the cluster" do
    conn =
      Map.merge(socket().assigns.conn, %{
        method: :kubectl,
        kube_clusters: [%{name: "prod", path: "/k/prod.yaml"}],
        kube_cluster: "/k/prod.yaml",
        kube_namespace: "",
        kube_namespaces: ["default", "prod"]
      })

    html =
      %{active: :gc, syntax: :erlang, conn: conn}
      |> BeamdashWeb.Layouts.header()
      |> rendered_to_string()

    assert html =~ ~s(phx-hook="NamespaceCombobox")
    assert html =~ ~s(data-options="[&quot;default&quot;,&quot;prod&quot;]")
    assert html =~ ~s(role="combobox")
    assert html =~ ~s(id="namespace-options")
  end

  test "other events and messages pass through to the page" do
    assert {:cont, _} = Connection.handle_event("sort", %{}, socket())
    assert {:cont, _} = Connection.handle_info(:tick, socket())
  end

  test "subscribing twice from one process sends each event once", %{node: node} do
    :ok = Target.subscribe()
    :ok = Target.subscribe()
    {:ok, _} = Target.connect(Atom.to_string(node), Fixture.cookie())
    assert_receive {:beamdash_target, {:connected, ^node}}
    refute_receive {:beamdash_target, {:connected, ^node}}, 200
  end

  # Do not use a real cluster or depend on kubectl's network timeout in CI.
  defp fake_kubectl do
    dir = Path.join(System.tmp_dir!(), "beamdash-kubectl-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    executable = Path.join(dir, "kubectl")
    File.write!(executable, "#!/bin/sh\nprintf 'no cluster\\n' >&2\nexit 1\n")
    File.chmod!(executable, 0o700)
    previous = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> (previous || ""))

    on_exit(fn ->
      if previous, do: System.put_env("PATH", previous), else: System.delete_env("PATH")
      File.rm_rf!(dir)
    end)
  end

  # The fake kubectl returns an error without reaching a cluster.
  defp empty_kubeconfig do
    path =
      Path.join(System.tmp_dir!(), "beamdash-empty-#{System.unique_integer([:positive])}.yaml")

    File.write!(path, "")
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp on_cluster(path, changes \\ %{}) do
    conn =
      socket().assigns.conn
      |> Map.merge(%{method: :direct, kube_cluster: path, kube_namespaces: ["stale"]})
      |> Map.merge(changes)

    Phoenix.Component.assign(socket(), :conn, conn)
  end

  test "switching to Kubernetes returns at once and lists namespaces in the background" do
    fake_kubectl()
    path = empty_kubeconfig()

    {:halt, s} =
      Connection.handle_event("set_conn_method", %{"method" => "kubectl"}, on_cluster(path))

    assert s.assigns.conn.method == :kubectl
    assert s.assigns.conn.kube_namespaces == []
    assert s.assigns.conn.error == nil
    assert_receive {:beamdash_kube_namespaces, ^path, _result}, 10_000

    {:halt, s} = Connection.handle_event("set_conn_method", %{"method" => "direct"}, s)
    assert s.assigns.conn.method == :direct
  end

  test "clicking Kubernetes while already on it does not list again" do
    fake_kubectl()
    path = empty_kubeconfig()

    {:halt, s} =
      Connection.handle_event("set_conn_method", %{"method" => "kubectl"}, on_cluster(path))

    assert_receive {:beamdash_kube_namespaces, ^path, _result}, 10_000

    {:halt, s} = Connection.handle_event("set_conn_method", %{"method" => "kubectl"}, s)
    assert s.assigns.conn.method == :kubectl
    refute_receive {:beamdash_kube_namespaces, _, _}, 300
  end

  test "a namespace listing for the current cluster fills the suggestions, quietly on failure" do
    path = "/k/prod.yaml"
    s = on_cluster(path, %{method: :kubectl, kube_namespaces: []})

    assert {:halt, ok} =
             Connection.handle_info(
               {:beamdash_kube_namespaces, path, {:ok, ["default", "pace-keeper"]}},
               s
             )

    assert ok.assigns.conn.kube_namespaces == ["default", "pace-keeper"]

    assert {:halt, failed} =
             Connection.handle_info({:beamdash_kube_namespaces, path, {:error, :x}}, ok)

    assert failed.assigns.conn.kube_namespaces == []
    assert failed.assigns.conn.error == nil
  end

  test "connect_kubectl with a container the page did not list does not connect" do
    conn =
      Map.merge(socket().assigns.conn, %{
        method: :kubectl,
        connecting: false,
        kube_cluster: "/tmp/prod.yaml",
        kube_namespace: "shop",
        kube_pod: "app-1",
        kube_containers: ["app", "sidecar"],
        kube_container: "app"
      })

    s = Phoenix.Component.assign(socket(), :conn, conn)
    container = "x\")||(@.name!=\""

    assert {:halt, unchanged} =
             Connection.handle_event(
               "connect_kubectl",
               %{"namespace" => "shop", "container" => container, "binary" => "/app/bin/a"},
               s
             )

    refute unchanged.assigns.conn.connecting
  end

  test "a namespace listing for another cluster is ignored" do
    s = on_cluster("/k/prod.yaml", %{method: :kubectl, kube_namespaces: ["default"]})

    assert {:halt, s} =
             Connection.handle_info(
               {:beamdash_kube_namespaces, "/other.yaml", {:ok, ["kube-system"]}},
               s
             )

    assert s.assigns.conn.kube_namespaces == ["default"]
  end

  test "picking another cluster clears the suggestions and lists the new one's" do
    fake_kubectl()
    old = empty_kubeconfig()
    new = empty_kubeconfig()
    listed = [%{name: "old", path: old}, %{name: "new", path: new}]
    s = on_cluster(old, %{method: :kubectl, kube_namespaces: ["default"], kube_clusters: listed})

    {:halt, s} = Connection.handle_event("select_kube_cluster", %{"cluster" => new}, s)
    assert s.assigns.conn.kube_cluster == new
    assert s.assigns.conn.kube_namespaces == []
    assert s.assigns.conn.error == nil
    assert_receive {:beamdash_kube_namespaces, ^new, _result}, 10_000
  end

  test "picking another cluster clears a listing's progress line" do
    fake_kubectl()
    old = empty_kubeconfig()
    new = empty_kubeconfig()

    progress = %{label: "Listing pods…", command: "kubectl get pods", since: 0, elapsed: 1}

    listed = [%{name: "old", path: old}, %{name: "new", path: new}]

    s =
      on_cluster(old, %{
        method: :kubectl,
        kube_progress: progress,
        kube_restore_ref: make_ref(),
        kube_clusters: listed
      })

    {:halt, s} = Connection.handle_event("select_kube_cluster", %{"cluster" => new}, s)
    assert s.assigns.conn.kube_progress == nil
    assert_receive {:beamdash_kube_namespaces, ^new, _result}, 10_000
  end

  test "picking another cluster is refused while a kubectl connect runs" do
    old = empty_kubeconfig()
    new = empty_kubeconfig()
    connecting = %{label: "Connecting…", command: nil, since: 0, elapsed: 1}

    s = on_cluster(old, %{method: :kubectl, connecting: connecting})

    assert {:halt, ^s} = Connection.handle_event("select_kube_cluster", %{"cluster" => new}, s)
  end

  test "a freshly mounted bar offers no namespaces yet" do
    assert mounted_bar().assigns.conn.kube_namespaces == []
  end

  test "Kubernetes selections survive reload and restore only available choices" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "beamdash-kube-selection-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    cluster = Path.join(dir, "prod.yaml")
    File.write!(cluster, "")
    executable = Path.join(dir, "kubectl")

    File.write!(executable, """
    #!/bin/sh
    case " $* " in
      *" get pods "*) printf 'pod-a pod-b' ;;
      *" get pod "*) printf 'app sidecar' ;;
      *" exec "*) printf '/app/bin/one\\n/app/bin/two\\n' ;;
      *) printf 'default prod' ;;
    esac
    """)

    File.chmod!(executable, 0o700)
    previous_path = System.get_env("PATH")
    previous_settings = Application.get_env(:beamdash, :settings_file)
    System.put_env("PATH", dir <> ":" <> (previous_path || ""))
    Application.put_env(:beamdash, :settings_file, Path.join(dir, "settings.json"))
    Settings.reload()

    on_exit(fn ->
      if previous_path, do: System.put_env("PATH", previous_path), else: System.delete_env("PATH")
      Application.put_env(:beamdash, :settings_file, previous_settings)
      Settings.reload()
      File.rm_rf!(dir)
    end)

    :ok = Settings.put_kubeconfig_dir(dir)

    :ok =
      Settings.put_kube_selection(%{
        "cluster" => cluster,
        "namespace" => "prod",
        "pod" => "pod-b",
        "container" => "sidecar",
        "binary" => "/app/bin/two"
      })

    :ok = Settings.reload()
    s = mounted_bar()
    assert s.assigns.conn.kube_cluster == cluster
    assert s.assigns.conn.kube_namespace == "prod"
    {:halt, s} = Connection.handle_event("set_conn_method", %{"method" => "kubectl"}, s)
    assert_receive {:beamdash_kube_listed, ref, ^cluster, "prod", result}, 10_000

    {:halt, stale} =
      Connection.handle_info({:beamdash_kube_listed, make_ref(), cluster, "prod", result}, s)

    assert stale.assigns.conn.kube_pods == nil
    partial = {:partial, %{pods: ["pod-a", "pod-b"], pod: "pod-b", error: :timeout}}

    {:halt, failed} =
      Connection.handle_info({:beamdash_kube_listed, ref, cluster, "prod", partial}, s)

    assert failed.assigns.conn.kube_pods == ["pod-a", "pod-b"]
    assert failed.assigns.conn.kube_pod == "pod-b"
    assert failed.assigns.conn.error != nil
    {:halt, s} = Connection.handle_info({:beamdash_kube_listed, ref, cluster, "prod", result}, s)
    assert s.assigns.conn.kube_pod == "pod-b"
    assert s.assigns.conn.kube_container == "sidecar"
    assert s.assigns.conn.kube_binary == "/app/bin/two"
    {:halt, s} = Connection.handle_event("select_kube_binary", %{"binary" => "/app/bin/one"}, s)
    :ok = Settings.reload()
    assert Settings.kube_selection()["binary"] == "/app/bin/one"
    assert s.assigns.conn.kube_binary == "/app/bin/one"

    :ok =
      Settings.put_kube_selection(%{
        "cluster" => cluster,
        "namespace" => "prod",
        "pod" => "gone",
        "container" => "gone",
        "binary" => "gone"
      })

    :ok = Settings.reload()

    {:halt, s} = Connection.handle_info(:beamdash_restore_saved_kube, mounted_bar())

    assert_receive {:beamdash_kube_listed, ref, ^cluster, "prod", result}, 10_000
    {:halt, s} = Connection.handle_info({:beamdash_kube_listed, ref, cluster, "prod", result}, s)
    assert s.assigns.conn.kube_pod == "pod-a"
    assert s.assigns.conn.kube_container == "app"
    assert s.assigns.conn.kube_binary == "/app/bin/one"

    :ok = Settings.put_connection_method(:kubectl)
    :ok = Settings.reload()

    socket =
      Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{
        transport_pid: self(),
        private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
      })

    {:halt, s} = Connection.on_mount(:default, %{}, %{}, socket)
    assert s.assigns.conn.method == :kubectl
    assert_receive :beamdash_restore_saved_kube
    {:halt, s} = Connection.handle_info(:beamdash_restore_saved_kube, s)
    assert_receive {:beamdash_kube_listed, ref, ^cluster, "prod", result}, 10_000
    {:halt, s} = Connection.handle_info({:beamdash_kube_listed, ref, cluster, "prod", result}, s)
    assert s.assigns.conn.kube_pod == "pod-a"
    assert s.assigns.conn.kube_container == "app"
    assert s.assigns.conn.kube_binary == "/app/bin/one"

    # every later page's bar fills from what kubectl just answered, without
    # running it again
    # (the listings the earlier restores started, answered by now)
    Process.sleep(300)
    flush_namespaces()

    {:halt, _} =
      Connection.handle_info({:beamdash_kube_namespaces, cluster, {:ok, ["default", "prod"]}}, s)

    {:halt, s} = Connection.on_mount(:default, %{}, %{}, socket)
    assert_receive :beamdash_restore_saved_kube
    {:halt, s} = Connection.handle_info(:beamdash_restore_saved_kube, s)
    refute_receive {:beamdash_kube_listed, _, _, _, _}, 300
    refute_receive {:beamdash_kube_namespaces, _, _}
    assert s.assigns.conn.kube_namespaces == ["default", "prod"]
    assert s.assigns.conn.kube_pods == ["pod-a", "pod-b"]
    assert s.assigns.conn.kube_pod == "pod-a"
    assert s.assigns.conn.kube_binary == "/app/bin/one"
  end

  test "a partial kubectl listing clears the containers and binaries of the old pod" do
    ref = make_ref()
    s = mounted_bar()

    s =
      Phoenix.Component.assign(s,
        conn:
          Map.merge(s.assigns.conn, %{
            kube_restore_ref: ref,
            kube_pod: "pod-a",
            kube_containers: ["app"],
            kube_container: "app",
            kube_binaries: ["/app/bin/one"],
            kube_binary: "/app/bin/one"
          })
      )

    partial = {:partial, %{pods: ["pod-a", "pod-b"], pod: "pod-b", error: :timeout}}
    {:halt, s} = Connection.handle_info({:beamdash_kube_listed, ref, "c", "prod", partial}, s)

    assert s.assigns.conn.kube_pod == "pod-b"
    assert s.assigns.conn.kube_containers == []
    assert s.assigns.conn.kube_container == nil
    assert s.assigns.conn.kube_binaries == []
    assert s.assigns.conn.kube_binary == nil
  end

  test "List pods is disabled while a kubectl connect runs, and a list request is ignored" do
    step = %{label: "Connecting…", command: nil, since: 0, elapsed: 0}

    conn = %{
      status: :disconnected,
      node: nil,
      info: nil,
      node_input: "",
      error: nil,
      method: :kubectl,
      kube_clusters: [%{name: "prod", path: "/kube/prod"}],
      kube_cluster: "/kube/prod",
      kube_namespace: "shop",
      kube_namespaces: [],
      kube_pods_listing: false,
      kube_restore_ref: nil,
      kube_pods: ["app-1"],
      kube_pod: "app-1",
      kube_containers: nil,
      kube_container: nil,
      kube_binaries: nil,
      kube_binary: nil,
      kube_progress: nil,
      connecting: step
    }

    html = bar(%{assigns: %{conn: conn}})
    assert html =~ ~r/<button[^>]*disabled[^>]*>\s*List pods/s

    s = Phoenix.Component.assign(mounted_bar(), conn: conn)
    {:halt, s} = Connection.handle_event("list_kube_pods", %{"namespace" => "shop"}, s)
    refute s.assigns.conn.kube_pods_listing
    assert s.assigns.conn.kube_restore_ref == nil
  end

  test "a list request after a real connect click starts no listing while the connect runs" do
    :ok = Target.subscribe_connecting()

    dir =
      Path.join(System.tmp_dir!(), "beamdash-slow-kubectl-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "kubectl"), "#!/bin/sh\nsleep 3\nexit 1\n")
    File.chmod!(Path.join(dir, "kubectl"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> path)

    on_exit(fn ->
      System.put_env("PATH", path)
      Target.disconnect()
      File.rm_rf!(dir)
    end)

    s =
      Phoenix.Component.assign(mounted_bar(),
        conn:
          Map.merge(mounted_bar().assigns.conn, %{
            method: :kubectl,
            kube_cluster: "/tmp/prod.yaml",
            kube_namespace: "shop",
            kube_pods: ["app-1"],
            kube_pod: "app-1",
            kube_containers: [],
            kube_container: "",
            kube_binaries: ["/app/bin/a"],
            kube_binary: "/app/bin/a"
          })
      )

    {:halt, s} =
      Connection.handle_event(
        "connect_kubectl",
        %{"namespace" => "shop", "container" => "", "binary" => "/app/bin/a"},
        s
      )

    assert s.assigns.conn.connecting

    {:halt, s} = Connection.handle_event("list_kube_pods", %{"namespace" => "other"}, s)
    refute s.assigns.conn.kube_pods_listing
    assert s.assigns.conn.kube_pods == ["app-1"]
    assert s.assigns.conn.kube_restore_ref == nil

    assert_receive {:beamdash_kube_batch, [{_ctx, _result}]}, 10_000
  end

  test "connect_kubectl with several checked pods connects each one with the first pod's binary" do
    s =
      Phoenix.Component.assign(mounted_bar(),
        conn:
          Map.merge(mounted_bar().assigns.conn, %{
            method: :kubectl,
            multiple: true,
            kube_cluster: "/tmp/prod.yaml",
            kube_namespace: "shop",
            kube_pods: ["app-1", "app-2"],
            kube_pods_checked: ["app-1", "app-2"],
            kube_pod: "app-1",
            kube_containers: [],
            kube_container: "",
            kube_binaries: ["/app/bin/a"],
            kube_binary: "/app/bin/a"
          })
      )

    {:halt, s} =
      Connection.handle_event(
        "connect_kubectl",
        %{"namespace" => "shop", "container" => "", "binary" => "/app/bin/a"},
        s
      )

    assert s.assigns.conn.connecting
    assert_receive {:beamdash_kube_batch, results}, 10_000
    assert Enum.map(results, fn {ctx, _} -> ctx.pod end) == ["app-1", "app-2"]
    assert Enum.all?(results, fn {ctx, _} -> ctx.binary == "/app/bin/a" end)
  end

  test "select_kube_pods lists the binaries from the first checked pod and ignores unknown pods" do
    s =
      Phoenix.Component.assign(mounted_bar(),
        conn:
          Map.merge(mounted_bar().assigns.conn, %{
            method: :kubectl,
            multiple: true,
            kube_cluster: "/tmp/prod.yaml",
            kube_namespace: "shop",
            kube_pods: ["app-1", "app-2"],
            kube_pods_checked: [],
            kube_pod: "",
            kube_containers: nil,
            kube_binaries: nil
          })
      )

    {:halt, s} =
      Connection.handle_event(
        "select_kube_pods",
        %{"namespace" => "shop", "pods" => ["app-2", "ghost", "app-1"]},
        s
      )

    assert s.assigns.conn.kube_pods_checked == ["app-2", "app-1"]
    assert s.assigns.conn.kube_pod == "app-2"
    assert s.assigns.conn.kube_pods_listing or s.assigns.conn.kube_restore_ref != nil
  end

  test "List pods fills the pod dropdown in the bar" do
    dir = Path.join(System.tmp_dir!(), "beamdash-list-pods-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    # the release binaries are read with kubectl exec, which can take a while
    File.write!(Path.join(dir, "kubectl"), """
    #!/bin/sh
    case " $* " in
      *" get pods "*) printf 'pod-a pod-b' ;;
      *" get pod "*) printf 'app' ;;
      *" exec "*) sleep 2; printf '/app/bin/one' ;;
      *) printf '' ;;
    esac
    """)

    File.chmod!(Path.join(dir, "kubectl"), 0o700)
    previous_path = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> (previous_path || ""))

    on_exit(fn ->
      if previous_path, do: System.put_env("PATH", previous_path), else: System.delete_env("PATH")
      File.rm_rf!(dir)
    end)

    path = empty_kubeconfig()
    s = on_cluster(path, %{method: :kubectl})

    {:halt, s} = Connection.handle_event("list_kube_pods", %{"namespace" => "shop"}, s)

    assert_receive {:beamdash_kube_event, ref, {:pods, pods} = event}, 10_000
    {:halt, s} = Connection.handle_info({:beamdash_kube_event, ref, event}, s)
    assert pods == ["pod-a", "pod-b"]
    assert s.assigns.conn.kube_pods == ["pod-a", "pod-b"]
    assert s.assigns.conn.kube_pods_listing
    assert bar(s) =~ ~s(id="select-kube-pod-form")

    assert_receive {:beamdash_kube_listed, ^ref, ^path, "shop", result}, 10_000
    {:halt, s} = Connection.handle_info({:beamdash_kube_listed, ref, path, "shop", result}, s)
    refute s.assigns.conn.kube_pods_listing
    assert s.assigns.conn.kube_pod == "pod-a"
  end

  test "the List pods form on a real page fills the pod dropdown" do
    dir = Path.join(System.tmp_dir!(), "beamdash-page-pods-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "kubectl"), """
    #!/bin/sh
    case " $* " in
      *" get pods "*) printf 'pod-a pod-b' ;;
      *" get pod "*) printf 'app' ;;
      *" exec "*) printf '/app/bin/one' ;;
      *) printf 'default' ;;
    esac
    """)

    File.chmod!(Path.join(dir, "kubectl"), 0o700)
    previous_path = System.get_env("PATH")
    previous_settings = Application.get_env(:beamdash, :settings_file)
    System.put_env("PATH", dir <> ":" <> (previous_path || ""))
    Application.put_env(:beamdash, :settings_file, Path.join(dir, "settings.json"))
    Settings.reload()
    :ok = Settings.put_connection_method(:kubectl)
    :ok = Settings.put_kubeconfig_dir(dir)
    path = Path.join(dir, "prod.yaml")
    File.write!(path, "")
    :ok = Settings.put_kube_selection(%{"cluster" => path})
    Settings.reload()

    on_exit(fn ->
      if previous_path, do: System.put_env("PATH", previous_path), else: System.delete_env("PATH")
      Application.put_env(:beamdash, :settings_file, previous_settings)
      Settings.reload()
      File.rm_rf!(dir)
    end)

    socket = mounted_bar()

    {:halt, s} =
      Phoenix.LiveView.Lifecycle.handle_event("list_kube_pods", %{"namespace" => "shop"}, socket)

    assert s.assigns.conn.kube_pods_listing

    assert_receive {:beamdash_kube_event, ref, {:pods, _}} = event, 10_000
    {:halt, s} = Phoenix.LiveView.Lifecycle.handle_info(event, s)
    assert s.assigns.conn.kube_pods == ["pod-a", "pod-b"]

    assert_receive {:beamdash_kube_listed, ^ref, _, "shop", _} = listed, 10_000
    {:halt, s} = Phoenix.LiveView.Lifecycle.handle_info(listed, s)
    assert s.assigns.conn.kube_pods == ["pod-a", "pod-b"]
    assert bar(s) =~ ~s(id="select-kube-pod-form")
  end

  test "switching to Direct clears a kubectl listing's progress line" do
    s =
      Phoenix.Component.assign(mounted_bar(),
        conn:
          Map.merge(mounted_bar().assigns.conn, %{
            method: :kubectl,
            kube_pods_listing: true,
            kube_restore_ref: make_ref(),
            kube_progress: %{
              label: "Listing pods…",
              command: "kubectl get pods",
              since: 0,
              elapsed: 1
            }
          })
      )

    {:halt, s} = Connection.handle_event("set_conn_method", %{"method" => "direct"}, s)

    assert s.assigns.conn.method == :direct
    assert s.assigns.conn.kube_progress == nil
    assert s.assigns.conn.kube_restore_ref == nil
    refute s.assigns.conn.kube_pods_listing
  end

  defp flush_namespaces do
    receive do
      {:beamdash_kube_namespaces, _, _} -> flush_namespaces()
    after
      0 -> :ok
    end
  end

  defp kube_socket(namespaces) do
    Phoenix.Component.assign(
      socket(),
      :conn,
      Map.merge(socket().assigns.conn, %{
        method: :kubectl,
        kube_clusters: [%{name: "prod", path: "/k/prod.yaml"}],
        kube_cluster: "/k/prod.yaml",
        kube_namespace: "",
        kube_namespaces: namespaces
      })
    )
  end

  test "the namespace field suggests the cluster's namespaces and still takes any name" do
    html = bar(kube_socket(["default", "pace-keeper"]))
    assert html =~ ~s(id="kube-namespace")
    assert html =~ ~s(phx-hook="NamespaceCombobox")
    assert html =~ ~s(data-options="[&quot;default&quot;,&quot;pace-keeper&quot;]")
    assert html =~ ~r/>\s*Cluster\s*</
    assert html =~ ~r/>\s*Namespace\s*</

    html = bar(kube_socket([]))
    assert html =~ ~s(id="kube-namespace")
    assert html =~ ~s(data-options="[]")
  end

  test "Direct shows labelled Node and Cookie fields" do
    html = bar(socket())
    assert html =~ ~r/>\s*Node\s*</
    assert html =~ ~r/>\s*Cookie\s*</
    assert html =~ ~s(class="seg method-switch")
  end

  test "saved connections get a checkbox and Connect selected only with multiple connections on" do
    :ok = LastConnection.forget()
    :ok = LastConnection.put(%{"kind" => "node", "node" => "api@a", "cookie" => ""})
    s = on_saved_tab(socket())
    s = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :connecting, nil))

    on = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :multiple, true))
    html = bar(on)
    assert html =~ ~s(name="ids[]")
    refute html =~ ~s(id="connect-selected")

    {:halt, selected} =
      Connection.handle_event(
        "saved_selection",
        %{"ids" => [hd(LastConnection.list())["id"]]},
        on
      )

    assert bar(selected) =~ ~s(id="connect-selected")
    assert bar(selected) =~ ~r/type="checkbox"[^>]*checked/

    off = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :multiple, false))
    html = bar(off)
    refute html =~ ~s(name="ids[]")
    refute html =~ ~s(id="connect-selected")

    {:halt, refused} =
      Connection.handle_event(
        "connect_saved_many",
        %{"ids" => [hd(LastConnection.list())["id"]]},
        off
      )

    assert refused.assigns.conn.error =~ "Allow multiple connections"
  end

  describe "connecting several saved connections at once" do
    setup do
      previous_method = Settings.connection_method()
      :ok = Settings.put_connection_method(:direct)
      :ok = Settings.put_multiple_connections(true)

      on_exit(fn ->
        for %{server: server} <- Connections.list(),
            server != Target,
            do: Connections.remove(server)

        Target.disconnect()
        Settings.put_multiple_connections(false)
        Settings.put_connection_method(previous_method)
      end)

      :ok
    end

    test "a checked saved connection goes through the batch and is connected and kept" do
      {_peer, node} = Fixture.start_peer()
      :ok = LastConnection.forget()

      :ok =
        LastConnection.put(%{
          "kind" => "node",
          "node" => Atom.to_string(node),
          "cookie" => Fixture.cookie()
        })

      ids = Enum.map(LastConnection.list(), & &1["id"])
      s = mounted_bar()
      s = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :multiple, true))

      {:halt, started} = Connection.handle_event("connect_saved_many", %{"ids" => ids}, s)
      assert started.assigns.conn.connecting

      assert_receive {:beamdash_saved_many, results}, 30_000
      {:halt, _} = Connection.handle_info({:beamdash_saved_many, results}, started)

      assert %{status: :connected, node: ^node} = Target.status()
      assert [%{"node" => saved}] = LastConnection.list()
      assert saved == Atom.to_string(node)
    end

    test "checked connections of different applications are refused before anything connects" do
      {_peer1, node1} = Fixture.start_peer()
      {_peer2, node2} = Fixture.start_peer()
      :ok = LastConnection.forget()

      for node <- [node1, node2] do
        :ok =
          LastConnection.put(%{
            "kind" => "node",
            "node" => Atom.to_string(node),
            "cookie" => Fixture.cookie()
          })
      end

      ids = Enum.map(LastConnection.list(), & &1["id"])
      s = mounted_bar()
      s = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :multiple, true))

      {:halt, refused} = Connection.handle_event("connect_saved_many", %{"ids" => ids}, s)
      assert refused.assigns.conn.error =~ "different applications"
      # The message names the entry that does not match, so it can be unchecked.
      assert refused.assigns.conn.error =~
               ~r/#{Regex.escape(Atom.to_string(node1))}|#{Regex.escape(Atom.to_string(node2))}/

      refute refused.assigns.conn.connecting
      refute_received {:beamdash_saved_many, _}
      assert Connections.list() == []
    end

    test "a checked pod with no recorded application is named as unknown in the refusal" do
      :ok = LastConnection.forget()

      for {app, pod} <- [
            {"registry.example/team/pace-keeper", "pace-keeper-0"},
            {"", "gateway-1"}
          ] do
        :ok =
          LastConnection.put(%{
            "kind" => "kubectl",
            "node" => "#{pod}@10.0.0.1",
            "app" => app,
            "pod" => pod,
            "kubeconfig" => "/tmp/kubeconfig",
            "namespace" => "prod"
          })
      end

      ids = Enum.map(LastConnection.list(), & &1["id"])
      s = mounted_bar()
      s = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :multiple, true))

      {:halt, refused} = Connection.handle_event("connect_saved_many", %{"ids" => ids}, s)
      error = refused.assigns.conn.error
      assert error =~ "different applications"
      assert error =~ "an unknown application"
      assert error =~ "pace-keeper-0 runs registry.example/team/pace-keeper"
      assert error =~ "gateway-1 runs an unknown application"
      assert error =~ "Uncheck one of them"
      refute refused.assigns.conn.connecting
    end

    test "Disconnect all ends every connection, next to Add connection and Show all" do
      {_peer1, node1} = Fixture.start_peer()
      {_peer2, node2} = Fixture.start_peer()
      {:ok, _} = Target.connect(Atom.to_string(node1), Fixture.cookie())

      {:ok, _} =
        Target.connect(Atom.to_string(node2), Fixture.cookie(), Connections.target_for_connect())

      assert length(Connections.list()) == 2

      s = mounted_bar()
      s = Phoenix.Component.assign(s, :conn, Map.put(s.assigns.conn, :multiple, true))
      html = bar(s)
      assert html =~ ~s(phx-click="disconnect_all")
      assert html =~ "Disconnect all"

      {:halt, _} = Connection.handle_event("disconnect_all", %{}, s)
      assert Connections.list() == []
      assert Target.status().status == :disconnected
    end
  end
end
