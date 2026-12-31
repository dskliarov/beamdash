defmodule BeamdashWeb.Connection do
  @moduledoc """
  `on_mount` hook that gives every page the connection bar
  (`BeamdashWeb.Layouts.header/1`): `@conn` holds the status, node, node
  info (OTP release, process count, memory, refreshed every 2 s), the node
  and cookie to offer in the form and a connection error. It handles the bar's `connect`
  and `disconnect` events on any tab.

  The page gets only its own connection's events, as `{:beamdash_target, _}`
  messages, through its own `Beamdash.Target.subscribe/1`. The hook hears
  every connection as `{:beamdash_target_event, _}` (`Target.subscribe_events/1`)
  and updates `@conn` from them.

  `@conn.plugins` holds the active plugins (`Beamdash.Plugins.active/1`)
  for the nav's Plugins menu, updated on `{:beamdash_plugins, :changed}`.
  A page that shows plugins can define `plugins_changed/2`: it gets the
  socket and the event (`:changed` or `{:removed, app}`) and returns the
  socket. Other `{:beamdash_plugins, _}` messages (an install's progress)
  go on to the page.

  `@conn.reconnecting` is `Beamdash.Target.reconnecting/1` while a lost
  connection is being tried again: the bar says so, with a Stop button
  (`stop_reconnect`).

  `@conn.connecting` and `@conn.kube_progress` are the step a kubectl connect
  or a pod listing is on (label, command, elapsed seconds), shown in the bar
  while it runs. `@conn.connecting_others` maps the server of each other
  connection that is connecting to its step, one bar line each.

  The Docker method lists the local containers that run a distributed BEAM
  (`Beamdash.Docker.list_nodes/1`, in the background, into
  `@conn.docker_nodes`) and connects to the one picked, reading its node
  name and cookie off the container, so there is nothing to type.

  The bar lists the saved connections (`Beamdash.LastConnection`, kept across
  restarts). Clicking one connects it, and each can be deleted. The form
  starts with the first saved node and cookie; a node typed in this session
  that failed to connect is offered instead until one succeeds.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, push_navigate: 2, redirect: 2]

  alias Beamdash.{Connections, Docker, Format, Kubectl, LastConnection, Settings, Target}

  @refresh_ms 2_000
  @last_node {__MODULE__, :last_node}
  @only_selected {__MODULE__, :only_selected}
  # the last kubectl listings (namespaces, a restored selection), so the
  # bar of each page mounted soon after fills without running kubectl again
  @kube_cache {__MODULE__, :kube_cache}
  @kube_cache_ms 60_000
  # a connect (one pod, or one saved connection in a batch) is given this long;
  # one that runs past it is that entry's error
  @connect_timeout 300_000
  @progress_ms 1_000

  def on_mount(:default, _params, session, socket) do
    selected = session["selected_node"]
    {server, status, node} = choose(selected)
    saved = LastConnection.list()
    direct = Enum.find(saved, &(&1["kind"] == "node")) || %{}
    kube_saved = Settings.kube_selection()
    clusters = kube_clusters(Settings.kubeconfig_dir())

    cluster =
      if Enum.any?(clusters.kube_clusters, &(&1.path == kube_saved["cluster"])),
        do: kube_saved["cluster"],
        else: clusters.kube_cluster

    socket =
      socket
      |> assign(
        :conn,
        Map.merge(clusters, %{
          server: server,
          selected_node: selected,
          status: status,
          node: node,
          connections: listed(clusters.kube_clusters),
          info: nil,
          info_ref: nil,
          node_input: if(node, do: Atom.to_string(node), else: last_node(direct["node"] || "")),
          cookie_input: direct["cookie"] || "",
          saved: saved,
          selected: LastConnection.selected(),
          error: nil,
          method: visible_method(Settings.connection_method()),
          multiple: Settings.multiple_connections?(),
          docker: Settings.docker_connections?(),
          panel: false,
          only_selected: :persistent_term.get(@only_selected, false),
          kube_cluster: cluster,
          kube_namespace:
            if(cluster == kube_saved["cluster"], do: kube_saved["namespace"], else: ""),
          kube_namespaces: [],
          kube_pod: "",
          kube_pods: nil,
          kube_pods_checked: [],
          kube_pods_listing: false,
          kube_target:
            if(status == :connected,
              do: kube_target(Target.source(server), clusters.kube_clusters)
            ),
          docker_target: if(status == :connected, do: docker_target(Target.source(server))),
          docker_nodes: nil,
          docker_container: "",
          docker_listing: false,
          docker_ref: nil,
          kube_restore_ref: nil,
          kube_containers: nil,
          kube_container: nil,
          kube_binaries: nil,
          kube_binary: nil,
          connecting: nil,
          connecting_others: %{},
          kube_progress: nil,
          progress_timer: false,
          reconnecting: if(status == :connected, do: nil, else: Target.reconnecting(server)),
          plugins: active_plugins()
        })
      )
      |> attach_hook(:conn_event, :handle_event, &handle_event/3)
      |> attach_hook(:conn_info, :handle_info, &handle_info/2)

    if connected?(socket) do
      subscribe_all()
      :ok = Connections.subscribe()
      :ok = Target.subscribe_connecting()
      :ok = Phoenix.PubSub.subscribe(Beamdash.PubSub, "plugins")
      send(self(), :beamdash_conn_tick)

      if socket.assigns.conn.method == :kubectl and status != :connected,
        do: send(self(), :beamdash_restore_saved_kube)

      if socket.assigns.conn.method == :docker and status != :connected,
        do: send(self(), :beamdash_list_docker)
    end

    # A page opened or refreshed with no connection goes to the root. The root and Settings
    # (where a connection is set up) stay.
    # A connection that is coming back (a reconnect is running) is waited for, as the tick does.
    if connected?(socket) and status != :connected and
         socket.assigns.conn.reconnecting == nil and
         socket.view not in [BeamdashWeb.SystemLive, BeamdashWeb.SettingsLive],
       do: {:halt, redirect(socket, to: "/")},
       else: {:cont, socket}
  end

  @doc false
  def handle_event("connect", %{"node" => node} = params, socket) do
    node = String.trim(node)
    :persistent_term.put(@last_node, node)
    cookie = params |> Map.get("cookie", "") |> String.trim()

    case Connections.find_node(node) do
      %{node: existing} ->
        {:halt,
         socket
         |> to_node(existing)
         |> update(notice: "#{existing} is already connected, so it is selected.")}

      nil ->
        identity = {:direct, Connections.node_app(node)}

        case if(node == "", do: :ok, else: Connections.check_application(identity, node)) do
          :ok ->
            connect_direct(socket, node, cookie, identity)

          {:error, reason} ->
            {:halt,
             update(socket, error: Format.error(reason), node_input: node, cookie_input: cookie)}
        end
    end
  end

  def handle_event("disconnect", params, socket) do
    case disconnect_server(socket, params) do
      nil ->
        {:halt, socket}

      server ->
        own? = server == socket.assigns.conn.server
        :ok = Connections.remove(server)

        socket = socket |> resolve() |> then(&if(own?, do: update(&1, connecting: nil), else: &1))
        {:halt, if(socket.assigns.conn.status == :connected, do: socket, else: to_root(socket))}
    end
  end

  def handle_event("disconnect_all", _params, socket) do
    for %{server: server} <- Connections.list(), do: :ok = Connections.remove(server)

    socket = socket |> resolve() |> update(connecting: nil)
    {:halt, to_root(socket)}
  end

  def handle_event("stop_reconnect", _params, socket) do
    :ok = Target.stop_reconnect(socket.assigns.conn.server)
    {:halt, update(socket, reconnecting: nil)}
  end

  def handle_event("toggle_panel", _params, socket) do
    socket = update(socket, panel: not socket.assigns.conn[:panel])

    if socket.assigns.conn.panel and socket.assigns.conn[:method] == :docker,
      do: {:halt, list_docker(socket)},
      else: {:halt, socket}
  end

  def handle_event("toggle_only_selected", _params, socket) do
    only_selected = not socket.assigns.conn[:only_selected]
    :persistent_term.put(@only_selected, only_selected)
    {:halt, update(socket, only_selected: only_selected)}
  end

  # namespaces are re-listed each time Kubernetes is picked from another
  # method, so ones created meanwhile show up too
  def handle_event("set_conn_method", %{"method" => method}, socket) do
    case method do
      "direct" -> {:halt, select_conn_method(socket, :direct)}
      "kubectl" -> {:halt, select_conn_method(socket, :kubectl)}
      "docker" -> {:halt, select_conn_method(socket, visible_method(:docker))}
      "saved" -> {:halt, select_conn_method(socket, :saved)}
      _ -> {:halt, socket}
    end
  end

  def handle_event(
        "select_kube_cluster",
        _params,
        %{assigns: %{conn: %{connecting: connecting}}} = socket
      )
      when connecting != nil,
      do: {:halt, socket}

  # picking a different cluster invalidates everything listed under the old
  # one, same reset `"select_kube_pod"` does for a different pod.
  def handle_event("select_kube_cluster", %{"cluster" => cluster}, socket) do
    if Enum.any?(Map.get(socket.assigns.conn, :kube_clusters, []), &(&1.path == cluster)) do
      Settings.put_kube_selection(%{"cluster" => cluster})

      {:halt,
       socket
       |> update(
         kube_cluster: cluster,
         kube_progress: nil,
         kube_namespace: "",
         kube_namespaces: [],
         kube_pods: nil,
         kube_pods_checked: [],
         kube_pods_listing: false,
         kube_restore_ref: nil,
         kube_pod: "",
         kube_containers: nil,
         kube_container: nil,
         kube_binaries: nil,
         kube_binary: nil,
         error: nil
       )
       |> list_namespaces()}
    else
      {:halt, socket}
    end
  end

  def handle_event(
        "list_kube_pods",
        _params,
        %{assigns: %{conn: %{connecting: connecting}}} = socket
      )
      when connecting != nil,
      do: {:halt, socket}

  def handle_event("list_kube_pods", %{"namespace" => namespace}, socket) do
    namespace = String.trim(namespace)
    cluster = socket.assigns.conn.kube_cluster
    saved = Settings.kube_selection()

    saved =
      if saved["cluster"] == cluster and saved["namespace"] == namespace,
        do: saved,
        else: %{"cluster" => cluster, "namespace" => namespace}

    Settings.put_kube_selection(saved)

    socket =
      update(socket,
        kube_namespace: namespace,
        kube_pods_listing: true,
        kube_pods: nil,
        kube_pods_checked: [],
        kube_pod: "",
        kube_containers: nil,
        kube_container: nil,
        kube_binaries: nil,
        kube_binary: nil,
        error: nil
      )

    {:halt, start_kube_listing(socket, cluster, namespace, :pods, saved)}
  end

  # picking a different pod from the dropdown re-lists its containers and
  # the release binaries, same as the initial pod listing does for the first pod.
  def handle_event("select_kube_pod", %{"namespace" => namespace, "pod" => pod}, socket) do
    namespace = String.trim(namespace)
    pod = String.trim(pod)

    Settings.put_kube_selection(%{
      "cluster" => socket.assigns.conn.kube_cluster,
      "namespace" => namespace,
      "pod" => pod
    })

    socket =
      update(socket,
        kube_pod: pod,
        kube_containers: nil,
        kube_container: nil,
        kube_binaries: nil,
        kube_binary: nil,
        error: nil
      )

    {:halt,
     start_kube_listing(
       socket,
       socket.assigns.conn.kube_cluster,
       namespace,
       {:pod, pod},
       Settings.kube_selection()
     )}
  end

  # With multiple connections on, the pod list is checkboxes. The first checked
  # pod is the one whose containers and binaries are listed; the connect uses
  # that binary for every checked pod.
  def handle_event("select_kube_pods", %{"namespace" => namespace} = params, socket) do
    conn = socket.assigns.conn
    namespace = String.trim(namespace)
    listed = Map.get(conn, :kube_pods) || []
    picked = params |> Map.get("pods", []) |> List.wrap() |> Enum.filter(&(&1 in listed))

    checked =
      Enum.filter(conn.kube_pods_checked, &(&1 in picked)) ++ (picked -- conn.kube_pods_checked)

    first = List.first(checked, "")

    cleared =
      update(socket,
        kube_pods_checked: checked,
        kube_pod: first,
        kube_containers: nil,
        kube_container: nil,
        kube_binaries: nil,
        kube_binary: nil,
        error: nil
      )

    cond do
      namespace != conn.kube_namespace ->
        {:halt, socket}

      checked == [] ->
        {:halt, cleared}

      first == conn.kube_pod and conn.kube_binaries != nil ->
        {:halt, update(socket, kube_pods_checked: checked)}

      true ->
        Settings.put_kube_selection(%{
          "cluster" => conn.kube_cluster,
          "namespace" => namespace,
          "pod" => first
        })

        {:halt,
         start_kube_listing(
           cleared,
           conn.kube_cluster,
           namespace,
           {:pod, first},
           Settings.kube_selection()
         )}
    end
  end

  # the container dropdown only shows for a pod with more than one
  # container (see `Beamdash.Kubectl.list_containers/4`'s doc); picking a
  # different one re-lists the release binaries there.
  def handle_event(
        "select_kube_container",
        %{"namespace" => namespace, "pod" => pod, "container" => container},
        socket
      ) do
    if container in (Map.get(socket.assigns.conn, :kube_containers) || []) do
      namespace = String.trim(namespace)
      pod = String.trim(pod)

      Settings.put_kube_selection(%{
        "cluster" => socket.assigns.conn.kube_cluster,
        "namespace" => namespace,
        "pod" => pod,
        "container" => container
      })

      socket =
        update(socket,
          kube_container: container,
          kube_binaries: nil,
          kube_binary: nil,
          error: nil
        )

      {:halt,
       start_kube_listing(
         socket,
         socket.assigns.conn.kube_cluster,
         namespace,
         {:container, pod, socket.assigns.conn.kube_containers, container},
         Settings.kube_selection()
       )}
    else
      {:halt, socket}
    end
  end

  def handle_event("select_kube_binary", %{"binary" => binary}, socket) do
    if binary in (socket.assigns.conn.kube_binaries || []) do
      save_kube_selection(socket, binary)
      {:halt, update(socket, kube_binary: binary)}
    else
      {:halt, socket}
    end
  end

  # The pod comes from the server's selection, not the form: while a pick is
  # still being listed the browser keeps sending the previous pod's hidden field.
  def handle_event(
        "connect_kubectl",
        %{"namespace" => namespace, "container" => container, "binary" => binary},
        socket
      ) do
    container = String.trim(container)
    namespace = String.trim(namespace)
    listed = ["" | Map.get(socket.assigns.conn, :kube_containers) || []]

    # the container, namespace and binary are the ones the page lists: a crafted event cannot
    # name another binary, which would run in every checked pod
    if socket.assigns.conn.connecting != nil or container not in listed or
         namespace != socket.assigns.conn.kube_namespace or
         binary not in (socket.assigns.conn.kube_binaries || []) do
      {:halt, socket}
    else
      cluster = socket.assigns.conn.kube_cluster
      pods = connect_pods(socket.assigns.conn)
      save_kube_selection(socket, binary)
      pid = self()

      ctxs =
        Enum.zip(pods, Connections.targets_for_connect(length(pods)))
        |> Enum.map(fn {pod, server} ->
          %{
            cluster: cluster,
            namespace: namespace,
            pod: pod,
            container: container,
            binary: binary,
            server: server
          }
        end)

      {:ok, _} =
        Task.start(fn ->
          # on_timeout: a pod that hangs is that pod's error, and the batch still
          # finishes. An ordered stream lines each result up with its ctx.
          results =
            ctxs
            |> Task.async_stream(&connect_pod/1,
              timeout: @connect_timeout,
              on_timeout: :kill_task,
              ordered: true
            )
            |> Enum.zip(ctxs)
            |> Enum.map(fn
              {{:ok, result}, _ctx} ->
                result

              {{:exit, :timeout}, ctx} ->
                abandon_connect(ctx.server)
                {ctx, {:error, :connect_timeout}}

              {{:exit, reason}, ctx} ->
                {ctx, {:error, reason}}
            end)

          send(pid, {:beamdash_kube_batch, results})
        end)

      label = if length(pods) > 1, do: "Connecting #{length(pods)} pods…", else: "Connecting…"
      {:halt, put_progress(socket, :connecting, progress_step(label, nil))}
    end
  end

  def handle_event("list_docker", _params, socket),
    do: {:halt, socket |> update(error: nil) |> list_docker()}

  def handle_event("select_docker_container", %{"container" => container}, socket) do
    if listed_container?(socket, container),
      do: {:halt, update(socket, docker_container: container)},
      else: {:halt, socket}
  end

  # Only a container the last listing found is connected to: the name comes
  # from the browser, and it ends up in a docker command line.
  def handle_event("connect_docker", %{"container" => container}, socket) do
    if socket.assigns.conn.connecting || not listed_container?(socket, container) do
      {:halt, socket}
    else
      {:halt, start_docker_connect(socket, container)}
    end
  end

  def handle_event("forget_saved", %{"id" => id}, socket) do
    LastConnection.delete(id)
    {:halt, update(socket, saved: LastConnection.list())}
  end

  def handle_event("connect_saved", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.conn.saved, &(&1["id"] == id)) do
      %{"kind" => "node"} = entry ->
        handle_event("connect", %{"node" => entry["node"], "cookie" => entry["cookie"]}, socket)

      %{"kind" => "docker"} = entry ->
        if socket.assigns.conn.connecting,
          do: {:halt, socket},
          else: {:halt, start_docker_connect(socket, entry["container"])}

      %{} = entry ->
        {:halt, connect_saved_kube(socket, entry)}

      _ ->
        {:halt, socket}
    end
  end

  def handle_event("saved_selection", params, socket) do
    connected = Enum.map(Connections.connected(), &to_string(&1.node))

    shown = for entry <- LastConnection.list(), entry["node"] not in connected, do: entry["id"]

    hidden = Enum.reject(LastConnection.selected(), &(&1 in shown))
    LastConnection.put_selected(hidden ++ List.wrap(Map.get(params, "ids", [])))
    {:halt, update(socket, selected: LastConnection.selected())}
  end

  def handle_event("connect_saved_many", params, socket) do
    conn = socket.assigns.conn
    ids = Map.get(params, "ids", [])
    connected = Enum.map(Connections.connected(), &to_string(&1.node))
    entries = Enum.filter(conn.saved, &(&1["id"] in ids and &1["node"] not in connected))

    cond do
      conn.connecting != nil ->
        {:halt, socket}

      not conn.multiple ->
        {:halt,
         update(socket,
           error: "Turn on Allow multiple connections in Settings to connect several at once."
         )}

      entries == [] ->
        {:halt, update(socket, error: "Check the saved connections that are not connected yet.")}

      true ->
        case check_batch(entries) do
          :ok -> {:halt, start_batch(socket, entries)}
          {:error, message} -> {:halt, update(socket, error: message)}
        end
    end
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  def handle_info(
        :beamdash_restore_saved_kube,
        %{assigns: %{conn: %{method: :kubectl, status: :disconnected}}} = socket
      ),
      do: {:halt, restore_saved_kube(socket)}

  def handle_info(:beamdash_restore_saved_kube, socket), do: {:halt, socket}

  def handle_info(:beamdash_list_docker, socket), do: {:halt, list_docker(socket)}

  def handle_info({:beamdash_docker_listed, ref, result}, socket) do
    if socket.assigns.conn.docker_ref == ref do
      case result do
        {:ok, nodes} ->
          names = Enum.map(nodes, & &1.container)
          picked = socket.assigns.conn[:docker_container]

          {:halt,
           update(socket,
             docker_nodes: nodes,
             docker_container: if(picked in names, do: picked, else: List.first(names) || ""),
             docker_listing: false,
             docker_ref: nil
           )}

        {:error, reason} ->
          {:halt,
           update(socket,
             docker_nodes: nil,
             docker_listing: false,
             docker_ref: nil,
             error: Format.error(reason)
           )}
      end
    else
      {:halt, socket}
    end
  end

  def handle_info({:beamdash_conn_info, ref, result}, socket) do
    conn = socket.assigns.conn

    if conn[:info_ref] == ref do
      case result do
        {:ok, %{node: node} = info} when node == conn.node and conn.status == :connected ->
          {:halt, update(socket, info_ref: nil, info: info)}

        _ ->
          {:halt, update(socket, info_ref: nil)}
      end
    else
      {:halt, socket}
    end
  end

  def handle_info({:beamdash_docker_connected, ctx, result}, socket) do
    if match?({:error, _}, result), do: Connections.discard(ctx.server)

    case result do
      {:error, :cancelled} ->
        {:halt, update(socket, connecting: nil)}

      {:ok, info} ->
        save_docker_connection(ctx.container, info)
        Connections.broadcast()

        {:halt,
         socket
         |> update(error: nil, connecting: nil, saved: LastConnection.list())
         |> to_system(info.node)}

      {:error, {:already_connected, node}} ->
        {:halt, socket |> already_connected(node) |> update(connecting: nil)}

      {:error, reason} ->
        {:halt, update(socket, error: Format.error(reason), connecting: nil)}
    end
  end

  def handle_info(:beamdash_conn_tick, socket) do
    Process.send_after(self(), :beamdash_conn_tick, @refresh_ms)
    {:halt, socket |> leave_if_all_lost() |> refresh()}
  end

  # The bar hears every connection (see subscribe_all/0), so these events do
  # not say which connection they are about. The bar is worked out again from
  # the connections. They are the bar's alone, so they stop here: pages have no
  # clause for them.
  def handle_info({:beamdash_target_event, {:connected, _node}}, socket) do
    socket = socket |> resolve() |> update(error: nil)
    {:halt, refresh(socket)}
  end

  def handle_info({:beamdash_target_event, {:disconnected, reason}}, socket) do
    lost = socket.assigns.conn.node
    error = if reason == :nodedown, do: "Lost the connection to #{lost}."
    Connections.prune()
    socket = socket |> resolve() |> update(error: error)

    socket =
      if socket.assigns.conn.status == :connected or reason == :reconnect,
        do: socket,
        else: to_root(socket)

    {:halt, socket}
  end

  # A page that shows every connection can define `connections_changed/1`.
  def handle_info({:beamdash_connections, :changed}, socket) do
    subscribe_all()
    socket = resolve(socket)

    socket =
      if function_exported?(socket.view, :connections_changed, 1),
        do: socket.view.connections_changed(socket),
        else: socket

    {:halt, socket}
  end

  # Broadcast on the "settings" topic, which `BeamdashWeb.Syntax` (mounted
  # before this hook) subscribes to. A new directory re-lists the clusters
  # and drops everything listed under the old ones, same as
  # "select_kube_cluster". A page can define `kubeconfig_dir_changed/2` to
  # follow the change as well.
  def handle_info({:beamdash_kubeconfig_dir, dir}, socket) do
    socket =
      if function_exported?(socket.view, :kubeconfig_dir_changed, 2),
        do: socket.view.kubeconfig_dir_changed(socket, dir),
        else: socket

    socket =
      socket
      |> update(
        kube_namespaces: [],
        kube_progress: nil,
        kube_pods: nil,
        kube_pods_checked: [],
        kube_pods_listing: false,
        kube_restore_ref: nil,
        kube_pod: "",
        kube_containers: nil,
        kube_container: nil,
        kube_binaries: nil,
        kube_binary: nil,
        error: nil
      )
      |> update(kube_clusters(dir))
      |> then(&update(&1, connections: listed(&1.assigns.conn.kube_clusters)))

    {:halt,
     if(socket.assigns.conn[:method] == :kubectl, do: list_namespaces(socket), else: socket)}
  end

  # the background listing started by `list_namespaces/1`; a reply for a
  # cluster no longer picked is dropped
  def handle_info({:beamdash_kube_namespaces, cluster, result}, socket) do
    if cluster == socket.assigns.conn.kube_cluster do
      namespaces =
        case result do
          {:ok, names} -> kube_cache_put({:namespaces, cluster}, names)
          {:error, _} -> []
        end

      {:halt, update(socket, kube_namespaces: namespaces)}
    else
      {:halt, socket}
    end
  end

  def handle_info({:beamdash_kube_listed, ref, cluster, namespace, result}, socket) do
    if socket.assigns.conn.kube_restore_ref == ref do
      case result do
        {status, %{} = listed} when status in [:ok, :partial] ->
          if status == :ok and Map.has_key?(listed, :pods),
            do: kube_cache_put({:restore, cluster, namespace, Settings.kube_selection()}, listed)

          socket = apply_listed(socket, status, listed)
          if status == :ok and listed[:pod], do: save_kube_selection(socket, listed[:binary])
          {:halt, socket}

        {:error, reason} ->
          {:halt,
           update(socket,
             kube_pods_listing: false,
             kube_restore_ref: nil,
             kube_progress: nil,
             error: Format.error(reason)
           )}
      end
    else
      {:halt, socket}
    end
  end

  def handle_info({:beamdash_kube_event, ref, event}, socket) do
    if socket.assigns.conn.kube_restore_ref == ref,
      do: {:halt, kube_event(socket, event)},
      else: {:halt, socket}
  end

  def handle_info({:beamdash_kube_connected, ctx, result}, socket),
    do: {:halt, finish_kube_connect(socket, ctx, result)}

  def handle_info({:beamdash_kube_batch, results}, socket) do
    [{first, _} | _] = results

    socket =
      results
      |> Enum.reduce(socket, fn {ctx, result}, acc ->
        finish_kube_connect(acc, ctx, result, false)
      end)
      |> update(connecting: nil, kube_pod: first.pod, error: batch_error(results))

    socket =
      case Enum.find(results, &match?({_, {:ok, _}}, &1)) do
        {_ctx, {:ok, info}} -> to_system(socket, info.node)
        nil -> select_existing(socket, results)
      end

    {:halt, socket}
  end

  def handle_info({:beamdash_connecting, server, step}, socket) do
    step = if step, do: progress_step(step.label, step.command)

    socket =
      if own_server?(socket, server),
        do: put_progress(socket, :connecting, step),
        else: put_other_progress(socket, server, step)

    {:halt, socket}
  end

  def handle_info(:beamdash_progress_tick, socket) do
    socket =
      socket
      |> tick_progress(:connecting)
      |> tick_progress(:kube_progress)
      |> tick_other_progress()

    if active_progress?(socket) do
      Process.send_after(self(), :beamdash_progress_tick, @progress_ms)
      {:halt, socket}
    else
      {:halt, update(socket, progress_timer: false)}
    end
  end

  def handle_info({:beamdash_plugins, event}, socket)
      when event == :changed or (is_tuple(event) and elem(event, 0) == :removed) do
    socket = update(socket, plugins: active_plugins())

    socket =
      if function_exported?(socket.view, :plugins_changed, 2),
        do: socket.view.plugins_changed(socket, event),
        else: socket

    {:halt, socket}
  end

  def handle_info({:beamdash_saved_many, results}, socket) do
    {ok, failed} =
      Enum.split_with(results, fn {_entry, _server, result} -> match?({:ok, _}, result) end)

    for {entry, server, {:ok, info}} <- ok do
      Connections.record_application(server, batch_identity(entry))
      save_batch_entry(entry, server, info)
    end

    for {_entry, server, _result} <- failed, do: Connections.discard(server)
    Connections.broadcast()

    socket =
      socket
      |> update(connecting: nil, saved: LastConnection.list())
      |> resolve()

    case {ok, failed} do
      {[{_, _, {:ok, info}} | _], []} -> {:halt, to_system(socket, info.node)}
      _ -> {:halt, update(socket, error: batch_message(ok, failed))}
    end
  end

  def handle_info(_message, socket), do: {:cont, socket}

  # One application per batch. A kubectl entry whose application is not known
  # yet is connected on its own, since two unknown ones could be different.
  # With "Same application only" off in Settings, any mix may be connected.
  defp check_batch([first | _] = entries) do
    identity = batch_identity(first)

    cond do
      not Settings.same_application_only?() ->
        :ok

      other = Enum.find(entries, &(batch_identity(&1) != identity)) ->
        {:error, mismatch_message(first, other)}

      length(entries) > 1 and identity in [{:kubectl, ""}, {:docker, ""}] ->
        {:error, "A saved connection of unknown application is connected on its own."}

      true ->
        case Connections.check_application(identity, batch_label(first)) do
          :ok -> :ok
          {:error, reason} -> {:error, Format.error(reason)}
        end
    end
  end

  # Names both entries that do not match, so the user can uncheck one of them. An
  # entry with no recorded application is "an unknown application".
  # The names can be equal: a direct node and a pod never count as the same application.
  defp mismatch_message(first, other) do
    if app_name(first) == app_name(other) do
      "#{batch_label(first)} and #{batch_label(other)} both run #{app_name(first)}, but one " <>
        "is a direct node and the other a Kubernetes pod. Connect each one on its own."
    else
      "The checked connections run different applications: #{batch_label(first)} runs " <>
        "#{app_name(first)}, and #{batch_label(other)} runs #{app_name(other)}. " <>
        "Uncheck one of them, or connect each one on its own."
    end
  end

  defp app_name(entry) do
    case batch_identity(entry) do
      {_kind, ""} -> "an unknown application"
      {_kind, app} -> app
    end
  end

  defp start_batch(socket, entries) do
    pid = self()
    work = Enum.zip(entries, Connections.targets_for_connect(length(entries)))

    {:ok, _} =
      Task.start(fn ->
        # As in the kube batch: a hung or crashed entry is its own error, and the
        # ordered stream lines each result up with its entry and server.
        results =
          work
          |> Task.async_stream(
            fn {entry, server} -> {entry, server, connect_entry(entry, server)} end,
            timeout: @connect_timeout,
            on_timeout: :kill_task,
            ordered: true
          )
          |> Enum.zip(work)
          |> Enum.map(fn
            {{:ok, result}, _} ->
              result

            {{:exit, :timeout}, {entry, server}} ->
              abandon_connect(server)
              {entry, server, {:error, :connect_timeout}}

            {{:exit, reason}, {entry, server}} ->
              {entry, server, {:error, reason}}
          end)

        send(pid, {:beamdash_saved_many, results})
      end)

    socket
    |> update(error: nil, notice: nil)
    |> put_progress(:connecting, progress_step("Connecting #{length(entries)} connections…", nil))
  end

  # A crash in one entry's connect is that entry's error, not a lost batch.
  defp connect_entry(entry, server) do
    connect_batch_entry(entry, server)
  catch
    kind, reason ->
      abandon_connect(server)
      {:error, {kind, reason}}
  end

  defp connect_batch_entry(%{"kind" => "node"} = entry, server) do
    cookie = if(entry["cookie"] in [nil, ""], do: nil, else: entry["cookie"])
    Target.connect(entry["node"], cookie, server)
  catch
    :exit, reason ->
      abandon_connect(server)
      {:error, {:connect_failed, reason}}
  end

  defp connect_batch_entry(%{"kind" => "docker"} = entry, server) do
    Target.connect_via_docker(entry["container"], server)
  catch
    :exit, reason ->
      abandon_connect(server)
      {:error, {:connect_failed, reason}}
  end

  defp connect_batch_entry(entry, server), do: Target.connect_saved_kubectl(entry, server)

  defp batch_identity(%{"kind" => "node", "node" => node}),
    do: {:direct, Connections.node_app(node)}

  defp batch_identity(%{"kind" => "docker"} = entry), do: {:docker, entry["app"] || ""}
  defp batch_identity(entry), do: {:kubectl, entry["app"] || ""}

  defp batch_label(%{"kind" => "node", "node" => node}), do: node
  defp batch_label(%{"kind" => "docker"} = entry), do: entry["container"]
  defp batch_label(entry), do: entry["pod"]

  defp save_batch_entry(%{"kind" => "node"} = entry, _server, _info) do
    LastConnection.put(%{
      "kind" => "node",
      "node" => entry["node"],
      "cookie" => entry["cookie"] || ""
    })
  end

  defp save_batch_entry(%{"kind" => "docker"} = entry, _server, info) do
    save_docker_connection(entry["container"], Map.put(info, :identity, batch_identity(entry)))
  end

  # connect_batch_entry sets no identity on the result, so it is built from the entry
  defp save_batch_entry(entry, server, info) do
    ctx = %{
      cluster: entry["kubeconfig"],
      namespace: entry["namespace"],
      pod: entry["pod"],
      container: entry["container"],
      binary: entry["binary"],
      server: server
    }

    save_kube_connection(ctx, %{node: info.node, identity: batch_identity(entry)})
  end

  defp batch_message(ok, failed) do
    failures =
      Enum.map_join(failed, "; ", fn {entry, _server, {:error, reason}} ->
        "#{batch_label(entry)}: #{Format.error(reason)}"
      end)

    if ok == [],
      do: failures,
      else: "Connected #{length(ok)} of #{length(ok) + length(failed)}. #{failures}"
  end

  # The session's node when it is still connected, else the first connected
  # node, else the default target, disconnected.
  defp choose(selected) do
    connected = Connections.connected()

    case Enum.find(connected, &(Atom.to_string(&1.node) == selected)) || List.first(connected) do
      nil -> {Target, :disconnected, nil}
      %{server: server, node: node} -> {server, :connected, node}
    end
  end

  defp resolve(socket) do
    conn = socket.assigns.conn
    {server, status, node} = choose(conn.selected_node)

    update(socket,
      server: server,
      status: status,
      node: node,
      info: if(status == :connected and node == conn.node, do: conn.info),
      info_ref:
        if(status == :connected and node == conn.node and server == conn.server,
          do: conn[:info_ref]
        ),
      connections: listed(conn.kube_clusters),
      kube_target:
        if(status == :connected,
          do: kube_target(Target.source(server), conn.kube_clusters)
        ),
      docker_target: if(status == :connected, do: docker_target(Target.source(server))),
      reconnecting: if(status == :connected, do: nil, else: Target.reconnecting(server))
    )
  end

  defp disconnect_server(_socket, %{"server" => key}) do
    case Connections.find_key(key) do
      %{server: server} -> server
      nil -> nil
    end
  end

  defp disconnect_server(socket, %{"node" => node}) do
    case Enum.find(Map.get(socket.assigns.conn, :connections, []), &(to_string(&1.node) == node)) do
      %{server: server} -> server
      nil -> socket.assigns.conn.server
    end
  end

  defp disconnect_server(socket, _params), do: socket.assigns.conn.server

  defp subscribe_all do
    Enum.each(Connections.list(), fn %{server: server} ->
      :ok = Target.subscribe_events(server)
    end)
  end

  # [] when the registry isn't there (it never breaks the bar)
  defp active_plugins do
    Beamdash.Plugins.active()
  catch
    :exit, _ -> []
  end

  defp listed(clusters) do
    for entry <- Connections.list() do
      source = if entry.status == :connected, do: Target.source(entry.server)

      entry
      |> Map.put(:kube_target, kube_target(source, clusters))
      |> Map.put(:docker_target, docker_target(source))
    end
  end

  @doc false
  def docker_target({:docker, %{container: container}}), do: %{container: container}
  def docker_target(_source), do: nil

  @doc false
  def kube_target({:kubectl, %{kubeconfig: kubeconfig, namespace: namespace, pod: pod}}, clusters)
      when is_binary(kubeconfig) do
    default = Path.rootname(Path.basename(kubeconfig))

    name =
      Enum.find_value(clusters, default, fn entry ->
        entry.path == kubeconfig && entry.name
      end)

    %{cluster: name, namespace: namespace, pod: pod}
  end

  def kube_target(_source, _clusters), do: nil

  # A page that was on a connection goes to the root once every connection is gone (none is
  # reconnecting). The tick finds a lost node even when its disconnect message did not arrive.
  # A page that never had a connection, such as Settings, stays.
  defp leave_if_all_lost(%{assigns: %{conn: %{status: :connected}}} = socket) do
    socket = resolve(socket)

    if socket.assigns.conn.status != :connected and socket.assigns.conn.reconnecting == nil,
      do: to_root(socket),
      else: socket
  end

  # A page that was not connected (opened during a reconnect, say) leaves once no reconnect is
  # running. The root and Settings stay, as they do on mount.
  defp leave_if_all_lost(socket) do
    if Target.reconnecting(socket.assigns.conn.server) == nil and
         socket.view not in [BeamdashWeb.SystemLive, BeamdashWeb.SettingsLive],
       do: to_root(socket),
       else: socket
  end

  # A port-forward can take longer than the refresh interval. Never make the
  # LiveView wait behind a node read or queue more than one read for this bar.
  defp refresh(%{assigns: %{conn: %{info_ref: ref}}} = socket) when is_reference(ref), do: socket

  defp refresh(%{assigns: %{conn: %{status: :connected, server: server}}} = socket) do
    owner = self()
    ref = make_ref()

    {:ok, _} =
      Task.start(fn ->
        result =
          try do
            Target.node_info(server)
          catch
            :exit, _ -> {:error, :not_connected}
          end

        send(owner, {:beamdash_conn_info, ref, result})
      end)

    update(socket, info_ref: ref)
  end

  defp refresh(%{assigns: %{conn: %{status: :disconnected} = conn}} = socket),
    do: update(socket, reconnecting: Target.reconnecting(conn.server))

  defp refresh(socket), do: socket

  # Suggestions for the namespace field, listed in the background so a slow
  # kubectl doesn't block the page; the reply arrives as
  # `{:beamdash_kube_namespaces, cluster, result}`. A cluster that forbids
  # listing namespaces (RBAC) just offers none, without an error: the field
  # still takes whatever name is typed.
  defp list_namespaces(%{assigns: %{conn: %{kube_cluster: nil}}} = socket),
    do: update(socket, kube_namespaces: [])

  defp list_namespaces(socket) do
    cluster = socket.assigns.conn.kube_cluster
    pid = self()

    {:ok, _} =
      Task.start(fn ->
        send(pid, {:beamdash_kube_namespaces, cluster, Kubectl.list_namespaces(cluster)})
      end)

    update(socket, kube_namespaces: [])
  end

  # A listing from the last @kube_cache_ms, or :none. (persistent_term:
  # written only when kubectl answers, read by every page's bar.)
  defp kube_cache_get(key) do
    case :persistent_term.get(@kube_cache, %{}) do
      %{^key => {at, value}} ->
        if System.monotonic_time(:millisecond) - at < @kube_cache_ms,
          do: {:ok, value},
          else: :none

      _ ->
        :none
    end
  end

  defp kube_cache_put(key, value) do
    cache = :persistent_term.get(@kube_cache, %{})

    :persistent_term.put(
      @kube_cache,
      Map.put(cache, key, {System.monotonic_time(:millisecond), value})
    )

    value
  end

  @doc false
  def forget_kube_cache, do: :persistent_term.erase(@kube_cache)

  @doc """
  The connection method the bar shows for `method`: Docker only while it is
  switched on in Settings (`Settings.docker_connections?/0`), Direct in its
  place otherwise. The last method is remembered across starts, so without
  this a bar could open on a Docker tab that has been turned off since.
  """
  def visible_method(:docker), do: if(Settings.docker_connections?(), do: :docker, else: :direct)
  def visible_method(method), do: method

  defp select_conn_method(socket, method) do
    :ok = Settings.put_connection_method(method)
    switched? = socket.assigns.conn[:method] != method
    socket = update(socket, method: method, error: nil)

    socket =
      if switched?,
        do:
          update(socket,
            kube_restore_ref: nil,
            kube_pods_listing: false,
            kube_progress: nil,
            docker_ref: nil,
            docker_listing: false
          ),
        else: socket

    cond do
      method == :kubectl and switched? -> restore_saved_kube(socket)
      method == :docker and switched? -> list_docker(socket)
      true -> socket
    end
  end

  # `docker ps` plus one `docker top` per running container, in a task: it
  # is quick locally, but a stuck Docker daemon must not freeze the bar. The
  # result comes back as `{:beamdash_docker_listed, ref, result}`, and only
  # the latest listing's is used.
  defp list_docker(socket) do
    ref = make_ref()
    pid = self()

    {:ok, _} =
      Task.start(fn -> send(pid, {:beamdash_docker_listed, ref, Docker.list_nodes()}) end)

    update(socket, docker_ref: ref, docker_listing: true)
  end

  defp listed_container?(socket, container),
    do: Enum.any?(socket.assigns.conn.docker_nodes || [], &(&1.container == container))

  defp start_docker_connect(socket, container) do
    ctx = %{container: container, server: Connections.target_for_connect()}
    pid = self()

    {:ok, _} =
      Task.start(fn -> send(pid, {:beamdash_docker_connected, ctx, connect_docker(ctx)}) end)

    socket
    |> update(error: nil, docker_container: container)
    |> put_progress(:connecting, progress_step("Connecting…", nil))
  end

  defp connect_docker(ctx) do
    with {:ok, image} <- Docker.image(ctx.container) do
      connect_as({:docker, Docker.image_repository(image)}, ctx.container, ctx.server, fn ->
        Target.connect_via_docker(ctx.container, ctx.server)
      end)
    end
  catch
    :exit, reason ->
      abandon_connect(ctx.server)
      {:error, {:connect_failed, reason}}
  end

  # No cookie is kept for a Docker connection: it is read off the container
  # again on each connect (see Beamdash.LastConnection).
  defp save_docker_connection(container, %{node: node, identity: {_kind, app}}) do
    LastConnection.put(%{
      "kind" => "docker",
      "node" => Atom.to_string(node),
      "app" => app,
      "container" => container
    })
  end

  defp already_connected(socket, node) do
    case Connections.find_node(Atom.to_string(node)) do
      %{node: existing} ->
        socket
        |> to_node(existing)
        |> update(notice: "#{existing} is already connected, so it is selected.")

      nil ->
        update(socket, error: "#{node} is already connected.")
    end
  end

  # From the cache when kubectl answered in the last minute (another
  # page's bar), else in the background.
  defp restore_saved_kube(socket) do
    cluster = socket.assigns.conn.kube_cluster
    namespace = Map.get(socket.assigns.conn, :kube_namespace, "")

    socket =
      case cluster && kube_cache_get({:namespaces, cluster}) do
        {:ok, names} -> update(socket, kube_namespaces: names)
        _ -> list_namespaces(socket)
      end

    case cluster && is_nil(socket.assigns.conn[:kube_pods]) &&
           kube_cache_get({:restore, cluster, namespace, Settings.kube_selection()}) do
      {:ok, restored} -> apply_listed(socket, :ok, restored)
      _ -> restore_saved_kube_listing(socket)
    end
  end

  defp restore_saved_kube_listing(socket) do
    if socket.assigns.conn.kube_cluster &&
         Map.get(socket.assigns.conn, :kube_namespace, "") != "" &&
         is_nil(socket.assigns.conn[:kube_pods]) do
      start_kube_listing(
        socket,
        socket.assigns.conn.kube_cluster,
        socket.assigns.conn.kube_namespace,
        :pods,
        Settings.kube_selection()
      )
      |> update(kube_pods_listing: true)
    else
      socket
    end
  end

  # The listing runs in a task, since a pod or container can be slow to answer.
  # Its steps and the pod names, once listed, come back as
  # `{:beamdash_kube_event, ref, event}`, and the result as
  # `{:beamdash_kube_listed, ref, cluster, namespace, result}`; anything for a
  # ref no longer current is dropped.
  defp start_kube_listing(socket, cluster, namespace, stage, saved) do
    ref = make_ref()
    pid = self()
    report = fn event -> send(pid, {:beamdash_kube_event, ref, event}) end

    {:ok, _} =
      Task.start(fn ->
        listed = kube_listing(cluster, namespace, stage, saved, report)
        send(pid, {:beamdash_kube_listed, ref, cluster, namespace, listed})
      end)

    update(socket, kube_restore_ref: ref)
  end

  defp kube_event(socket, {:progress, label, command}),
    do: put_progress(socket, :kube_progress, progress_step(label, command))

  defp kube_event(socket, {:pods, pods}), do: update(socket, kube_pods: pods)

  defp kube_listing(cluster, namespace, :pods, saved, report) do
    case Kubectl.list_pods(cluster, namespace, reported(report, "Listing pods in #{namespace}")) do
      {:ok, []} ->
        {:ok, %{pods: []}}

      {:ok, pods} ->
        report.({:pods, pods})
        same_namespace = saved["cluster"] == cluster and saved["namespace"] == namespace
        pod = if same_namespace and saved["pod"] in pods, do: saved["pod"], else: List.first(pods)
        container_listing(cluster, namespace, pod, %{pods: pods}, saved, report)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp kube_listing(cluster, namespace, {:pod, pod}, saved, report),
    do: container_listing(cluster, namespace, pod, %{}, saved, report)

  defp kube_listing(cluster, namespace, {:container, pod, containers, container}, saved, report) do
    listed = %{pod: pod, containers: containers, container: container}
    binary_listing(cluster, namespace, pod, container, listed, saved, report)
  end

  defp container_listing(cluster, namespace, pod, listed, saved, report) do
    case Kubectl.list_containers(
           cluster,
           namespace,
           pod,
           reported(report, "Listing containers of #{pod}")
         ) do
      {:ok, containers} ->
        same_pod =
          saved["cluster"] == cluster and saved["namespace"] == namespace and saved["pod"] == pod

        container =
          if same_pod and saved["container"] in containers,
            do: saved["container"],
            else: List.first(containers)

        listed = Map.merge(listed, %{pod: pod, containers: containers, container: container})
        binary_listing(cluster, namespace, pod, container, listed, saved, report)

      {:error, reason} ->
        {:partial, Map.merge(listed, %{pod: pod, error: reason})}
    end
  end

  defp binary_listing(cluster, namespace, pod, container, listed, saved, report) do
    label = "Listing release binaries in #{container}"

    case Kubectl.list_binaries(cluster, namespace, pod, container, reported(report, label)) do
      {:ok, binaries} ->
        same_container =
          saved["cluster"] == cluster and saved["namespace"] == namespace and
            saved["pod"] == pod and saved["container"] == container

        binary =
          if same_container and saved["binary"] in binaries,
            do: saved["binary"],
            else: List.first(binaries)

        {:ok, Map.merge(listed, %{binaries: binaries, binary: binary})}

      {:error, reason} ->
        {:partial, Map.put(listed, :error, reason)}
    end
  end

  defp reported(report, label) do
    fn args ->
      report.({:progress, label, Kubectl.command_line(args)})
      Kubectl.run_kubectl(args)
    end
  end

  defp apply_listed(socket, status, listed) do
    fields =
      %{pod: nil, containers: [], container: nil, binaries: [], binary: nil}
      |> Map.merge(listed)
      |> Map.take([:pods, :pod, :containers, :container, :binaries, :binary])
      |> Map.new(fn {key, value} -> {:"kube_#{key}", value} end)

    update(
      socket,
      Map.merge(fields, %{
        kube_pods_listing: false,
        kube_restore_ref: nil,
        kube_progress: nil,
        error: if(status == :partial, do: Format.error(listed.error))
      })
    )
  end

  defp connect_direct(socket, node, cookie, identity) do
    server = Connections.target_for_connect()

    case Target.connect(node, if(cookie == "", do: nil, else: cookie), server) do
      {:ok, info} ->
        Connections.record_application(server, identity)
        # remembered for the form, also after a restart
        LastConnection.put(%{"kind" => "node", "node" => node, "cookie" => cookie})
        :persistent_term.erase(@last_node)
        Connections.broadcast()

        {:halt,
         socket
         |> update(
           error: nil,
           notice: nil,
           cookie_input: cookie,
           saved: LastConnection.list(),
           node_input: node,
           selected_node: Atom.to_string(info.node)
         )
         |> resolve()
         |> update(info: info)
         |> to_system(info.node)}

      {:error, reason} ->
        Connections.discard(server)

        {:halt,
         update(socket, error: Format.error(reason), node_input: node, cookie_input: cookie)}
    end
  end

  defp connect_pods(%{multiple: true, kube_pod: pod, kube_pods_checked: [pod | _] = checked}),
    do: checked

  defp connect_pods(conn), do: [conn.kube_pod]

  # Each pod's own result sets or clears `error`, so after a batch the message
  # would only describe the last pod to finish. This names every failed pod.
  defp batch_error(results) do
    failures =
      for {ctx, {:error, reason}} <- results,
          reason != :cancelled,
          not selectable?(reason),
          do: {ctx, reason}

    case failures do
      [] ->
        nil

      [{_ctx, reason}] when length(results) == 1 ->
        failure_message(reason)

      _ ->
        "Could not connect #{length(failures)} of #{length(results)} pods. " <>
          Enum.map_join(failures, " ", fn {ctx, reason} ->
            "#{ctx.pod}: #{failure_message(reason)}"
          end)
    end
  end

  # A pod whose node is already connected is not a failure: its node is selected.
  defp selectable?({:already_connected, node}),
    do: Connections.find_node(Atom.to_string(node)) != nil

  defp selectable?(_reason), do: false

  defp failure_message({:already_connected, node}), do: "#{node} is already connected."
  defp failure_message(reason), do: Format.error(reason)

  # When no pod connected, a batch that found an existing node selects it, as one pod does.
  defp select_existing(socket, results) do
    Enum.find_value(results, socket, fn
      {_ctx, {:error, {:already_connected, node}}} ->
        case Connections.find_node(Atom.to_string(node)) do
          %{node: existing} -> to_node(socket, existing)
          nil -> nil
        end

      _ ->
        nil
    end)
  end

  # `navigate` is false in a batch: LiveView allows one redirect per socket, so
  # the batch redirects once, after every pod has finished.
  defp finish_kube_connect(socket, ctx, result, navigate \\ true) do
    if match?({:error, _}, result), do: Connections.discard(ctx.server)

    case result do
      {:error, :cancelled} ->
        update(socket, connecting: nil)

      {:ok, info} ->
        save_kube_connection(ctx, info)
        Connections.broadcast()

        socket
        |> update(
          error: nil,
          connecting: nil,
          kube_namespace: ctx.namespace,
          kube_pod: ctx.pod,
          kube_container: ctx.container,
          kube_binary: ctx.binary,
          saved: LastConnection.list()
        )
        |> then(&if(navigate, do: to_system(&1, info.node), else: &1))

      {:error, {:saved_pod_unavailable, reason}} ->
        saved_pod_unavailable(socket, ctx, reason)

      {:error, {:already_connected, node}} ->
        socket =
          case Connections.find_node(Atom.to_string(node)) do
            %{node: existing} ->
              socket
              |> then(&if(navigate, do: to_node(&1, existing), else: &1))
              |> update(notice: "#{existing} is already connected, so it is selected.")

            nil ->
              update(socket, error: "#{node} is already connected.")
          end

        update(socket, connecting: nil)

      {:error, reason} ->
        update(socket,
          error: Format.error(reason),
          connecting: nil,
          kube_namespace: ctx.namespace,
          kube_pod: ctx.pod,
          kube_container: ctx.container,
          kube_binary: ctx.binary
        )
    end
  end

  # One pod of a connect. A crash here is that pod's error, so the batch still
  # reports every pod.
  defp connect_pod(ctx) do
    {ctx, connect_kubectl(ctx)}
  catch
    kind, reason ->
      abandon_connect(ctx.server)
      {ctx, {:error, {kind, reason}}}
  end

  # A connect the batch gave up on (its call timed out or exited, or the batch timed out) can
  # still finish on its server, and would stay connected behind the error. Disconnecting the
  # server cancels that connect: when it finishes, its tunnel is closed, so no kubectl is left.
  defp abandon_connect(server) do
    Target.disconnect(server)
  catch
    :exit, _reason -> :ok
  end

  defp connect_kubectl(ctx) do
    container = if ctx.container in [nil, ""], do: nil, else: ctx.container

    with {:ok, image} <- Kubectl.pod_image(ctx.cluster, ctx.namespace, ctx.pod, container) do
      connect_as({:kubectl, Kubectl.image_repository(image)}, ctx.pod, ctx.server, fn ->
        Target.connect_via_kubectl(
          ctx.cluster,
          ctx.namespace,
          ctx.pod,
          ctx.container,
          ctx.binary,
          ctx.server
        )
      end)
    end
  catch
    :exit, reason ->
      abandon_connect(ctx.server)
      {:error, {:connect_failed, reason}}
  end

  defp connect_saved(entry, server) do
    connect_as({:kubectl, entry["app"]}, entry["pod"], server, fn ->
      Target.connect_saved_kubectl(entry, server)
    end)
  catch
    :exit, reason ->
      abandon_connect(server)
      {:error, {:connect_failed, reason}}
  end

  defp connect_as(identity, label, server, connect) do
    with :ok <- Connections.check_application(identity, label),
         {:ok, info} <- connect.() do
      Connections.record_application(server, identity)
      {:ok, Map.put(info, :identity, identity)}
    end
  end

  defp connect_saved_kube(socket, entry) do
    if socket.assigns.conn.connecting do
      socket
    else
      ctx = %{
        cluster: entry["kubeconfig"],
        namespace: entry["namespace"],
        pod: entry["pod"],
        container: entry["container"],
        binary: entry["binary"],
        server: Connections.target_for_connect()
      }

      Settings.put_kube_selection(%{
        "cluster" => ctx.cluster,
        "namespace" => ctx.namespace,
        "pod" => ctx.pod,
        "container" => ctx.container,
        "binary" => ctx.binary
      })

      pid = self()

      {:ok, _} =
        Task.start(fn ->
          send(pid, {:beamdash_kube_connected, ctx, connect_saved(entry, ctx.server)})
        end)

      socket
      |> update(
        kube_cluster: ctx.cluster,
        kube_namespace: ctx.namespace,
        kube_pod: ctx.pod,
        kube_container: ctx.container,
        kube_binary: ctx.binary,
        error: nil
      )
      |> put_progress(:connecting, progress_step("Connecting…", nil))
    end
  end

  defp save_kube_connection(ctx, %{node: node, identity: {_kind, app}}) do
    LastConnection.put(%{
      "kind" => "kubectl",
      "node" => Atom.to_string(node),
      "app" => app,
      "cookie" => cookie_text(Target.cookie(ctx.server)),
      "kubeconfig" => ctx.cluster,
      "namespace" => ctx.namespace,
      "pod" => ctx.pod,
      "container" => ctx.container,
      "binary" => ctx.binary
    })
  end

  defp cookie_text(nil), do: ""
  defp cookie_text(cookie) when is_atom(cookie), do: Atom.to_string(cookie)
  defp cookie_text(cookie) when is_binary(cookie), do: cookie

  defp saved_pod_unavailable(socket, ctx, reason) do
    socket
    |> update(
      error:
        "Could not reach the saved pod #{ctx.pod} (#{Format.error(reason)}). Pick a pod and connect.",
      connecting: nil,
      kube_namespace: ctx.namespace,
      kube_pods: nil,
      kube_pods_checked: [],
      kube_pods_listing: true,
      kube_pod: "",
      kube_containers: nil,
      kube_container: nil,
      kube_binaries: nil,
      kube_binary: nil
    )
    |> start_kube_listing(ctx.cluster, ctx.namespace, :pods, %{
      "cluster" => ctx.cluster,
      "namespace" => ctx.namespace,
      "pod" => ""
    })
  end

  # One tick chain at a time: it runs while any progress is active and clears
  # `progress_timer` when it stops, so a step set later starts a new chain.
  defp own_server?(socket, server),
    do: GenServer.whereis(server) == GenServer.whereis(socket.assigns.conn.server)

  defp put_progress(socket, key, step) do
    socket |> update([{key, step}]) |> start_progress_timer(step)
  end

  defp put_other_progress(socket, server, step) do
    others = socket.assigns.conn.connecting_others

    others =
      if step, do: Map.put(others, server, step), else: Map.delete(others, server)

    socket |> update(connecting_others: others) |> start_progress_timer(step)
  end

  defp start_progress_timer(socket, nil), do: socket

  defp start_progress_timer(socket, _step) do
    if socket.assigns.conn.progress_timer do
      socket
    else
      Process.send_after(self(), :beamdash_progress_tick, @progress_ms)
      update(socket, progress_timer: true)
    end
  end

  defp progress_step(label, command),
    do: %{label: label, command: command, since: System.monotonic_time(:millisecond), elapsed: 0}

  defp active_progress?(socket) do
    map_size(socket.assigns.conn.connecting_others) > 0 or
      Enum.any?([:connecting, :kube_progress], fn key -> socket.assigns.conn[key] end)
  end

  defp tick_progress(socket, key) do
    case socket.assigns.conn[key] do
      nil -> socket
      step -> update(socket, [{key, %{step | elapsed: elapsed(step)}}])
    end
  end

  defp tick_other_progress(socket) do
    others =
      Map.new(socket.assigns.conn.connecting_others, fn {server, step} ->
        {server, %{step | elapsed: elapsed(step)}}
      end)

    update(socket, connecting_others: others)
  end

  defp elapsed(step), do: div(System.monotonic_time(:millisecond) - step.since, 1000)

  # Read at mount and when the directory changes in Settings, not re-listed
  # on every render: the set of kubeconfig files rarely changes mid-session.
  defp kube_clusters(dir) do
    {clusters, error} =
      case Kubectl.list_kubeconfigs(dir) do
        {:ok, clusters} -> {clusters, nil}
        {:error, reason} -> {[], Format.error(reason)}
      end

    %{
      kube_dir: dir,
      kube_clusters: clusters,
      kube_cluster: clusters |> List.first() |> then(&(&1 && &1.path)),
      kube_cluster_error: error
    }
  end

  # A connect from the bar lands on the System tab, the node's overview
  # (staying put when already there).
  # The selection is stored by the controller, so every selection goes through
  # it and the page reloads. Without a path, the controller returns to the page
  # the request came from.
  defp to_system(socket, node), do: select_and_go(socket, node, "/system")

  defp to_node(socket, node), do: select_and_go(socket, node, nil)

  defp select_and_go(socket, node, path) do
    params = %{"node" => Atom.to_string(node)}
    params = if path, do: Map.put(params, "return_to", path), else: params
    redirect(socket, to: "/connections/select?" <> URI.encode_query(params))
  end

  defp to_root(%{view: BeamdashWeb.SystemLive} = socket), do: socket
  defp to_root(socket), do: push_navigate(socket, to: "/")

  defp update(socket, changes),
    do: assign(socket, :conn, Map.merge(socket.assigns.conn, Map.new(changes)))

  defp save_kube_selection(socket, binary) do
    conn = socket.assigns.conn

    Settings.put_kube_selection(%{
      "cluster" => conn.kube_cluster,
      "namespace" => conn.kube_namespace,
      "pod" => conn.kube_pod,
      "container" => conn.kube_container,
      "binary" => binary
    })
  end

  @doc "Forgets a node typed in this session that did not connect."
  def forget_typed do
    :persistent_term.erase(@last_node)
    :ok
  end

  defp last_node(saved), do: :persistent_term.get(@last_node, saved)
end
