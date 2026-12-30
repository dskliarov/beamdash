defmodule Beamdash.Target do
  @moduledoc """
  The connection to the node being inspected (one node at a time).

  Connecting:

    1. starts distribution on this VM if it is not already running,
       choosing short or long names to match the target,
    2. sets the cookie for that one node (other connections are unaffected),
    3. connects as a *hidden* node, so we never show up in the target's
       `nodes()` or join its cluster,
    4. loads the helper modules (`:beamdash_agent` for process info,
       `:beamdash_trace_agent` for tracing) and reads basic node info.

  `connect_via_kubectl/5` reaches a node in a Kubernetes pod the same way,
  but first opens a `kubectl port-forward` tunnel to it (see
  `Beamdash.Kubectl`) and discovers its node name and cookie from the pod
  itself, since the pod's advertised address is not otherwise reachable
  through the forwarded port. The tunnel is closed whenever the connection
  it was opened for ends, same as a direct connection's distribution link.

  `connect_via_docker/2` reaches a node in a local Docker container: its
  node name and cookie are read off the container, and the node is routed
  to the container's IP (see `Beamdash.Docker`). There's no tunnel, only
  that route, which is removed the same way a tunnel is closed.

  Subscribers receive `{:beamdash_target, {:connected, node}}` and
  `{:beamdash_target, {:disconnected, reason}}`. A kubectl connection runs
  in the background: its steps go to the `subscribe_connecting/0` topic as
  `{:beamdash_connecting, server, %{label: label, command: command | nil}}`
  (`server` is this process's pid), and `{:beamdash_connecting, server, nil}`
  once it ends. Only the connection bar listens
  there, so the pages and processes subscribed above never see them.

  With auto-reconnect on (`Beamdash.Settings.auto_reconnect?/0`), a
  connection lost to the node going down (or its kubectl tunnel failing)
  is tried again the way it was made, in the background, after 1, 2, 5,
  10 and then every 15 s, until it succeeds, the user connects or
  disconnects, or the setting is turned off. `reconnecting/1` says how
  it goes; success is an ordinary `{:connected, node}`.

  `switch/2` moves the connection to another node of the attached node's
  cluster: directly with the cookie the attached node uses for it, or,
  when attached through kubectl, through a new tunnel to the pod running
  that node.
  """

  use GenServer
  require Logger

  alias Beamdash.{AgentLoader, Docker, Kubectl, Settings}

  @connect_timeout 15_000
  @kubectl_connect_timeout 60_000
  @connecting_topic "target:connecting"

  @reconnect_delays [1_000, 2_000, 5_000, 10_000, 15_000]
  # The VM does not run while the machine sleeps, so a wall clock that moved
  # on much further than the monotonic one is a sleep that just ended.
  @wake_check_ms 5_000
  @wake_gap_ms 30_000

  defstruct node: nil,
            subscribers: %{},
            event_subscribers: %{},
            tunnel: nil,
            source: nil,
            params: nil,
            cookie: nil,
            reconnect: nil,
            pending: nil,
            auto_reconnect: nil,
            reconnect_delays: @reconnect_delays,
            clock: nil,
            last_clock: nil,
            wake_check_ms: @wake_check_ms

  ## API

  @doc """
  Options: `:name`, and for tests `:auto_reconnect` (a 0-arity function
  read when a connection is lost and before each try; default
  `Beamdash.Settings.auto_reconnect?/0`) and `:reconnect_delays` (ms
  between tries, the last one repeating).
  """
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Connects to `node` (a string like `\"foo@host\"` or just `\"foo\"`)."
  def connect(node, cookie \\ nil, server \\ __MODULE__) do
    GenServer.call(server, {:connect, node, cookie}, @connect_timeout)
  end

  @doc """
  Connects to a node running as `binary` (a release binary path, see
  `Beamdash.Kubectl.list_binaries/5`) in `container` (see
  `Beamdash.Kubectl.list_containers/4`; `nil` or `""` for a single-container
  pod) in `pod`, in `namespace`, in the cluster `kubeconfig` points at (see
  `Beamdash.Kubectl.list_kubeconfigs/1`; `nil` or `""` uses `kubectl`'s own
  ambient config), by opening a `kubectl port-forward` tunnel to it and
  discovering its node name and cookie from the pod itself.
  """
  def connect_via_kubectl(kubeconfig, namespace, pod, container, binary, server \\ __MODULE__) do
    GenServer.call(
      server,
      {:connect_kubectl, kubeconfig, namespace, pod, container, binary},
      @kubectl_connect_timeout
    )
  end

  @doc """
  Connects to the pod of a saved kubectl connection (an entry of
  `Beamdash.LastConnection`), with the node and cookie saved for it, so no
  pod listing or discovery runs. When the node refuses the saved cookie, the
  node and cookie are read from the pod again. When the pod cannot be reached,
  the answer is `{:error, {:saved_pod_unavailable, reason}}`.
  """
  def connect_saved_kubectl(entry, server \\ __MODULE__) do
    GenServer.call(server, {:connect_saved_kubectl, entry}, 2 * @kubectl_connect_timeout)
  end

  @doc """
  Connects to the node running in the local Docker `container` (a name from
  `Beamdash.Docker.list_nodes/1`), with the node name and cookie read off the
  container itself.
  """
  def connect_via_docker(container, server \\ __MODULE__) when is_binary(container) do
    GenServer.call(server, {:connect_docker, container}, @kubectl_connect_timeout)
  end

  @doc "The cookie the attached node was connected with, `nil` when not connected."
  def cookie(server \\ __MODULE__), do: GenServer.call(server, :cookie)

  def disconnect(server \\ __MODULE__), do: GenServer.call(server, :disconnect)

  @doc """
  Connects to `node`, a node the attached node is connected to. Directly
  attached, with the cookie the attached node uses for it. Attached through
  kubectl, `node`'s pod (see `Beamdash.Kubectl.find_pod/4`) is connected to
  the same way as the current one: same cluster, container name and
  binary, since a pod's peers aren't reachable through its own tunnel.
  Attached through Docker, the container running `node` is looked up
  (`Beamdash.Docker.find_container/2`) and connected to the same way.
  """
  def switch(node, server \\ __MODULE__) when is_atom(node),
    do: GenServer.call(server, {:switch, node}, @kubectl_connect_timeout + Settings.rpc_timeout())

  @doc """
  How the attached node reaches `node`, for a connection of its own:
  `{:direct, cookie}`, `{:kubectl, kubeconfig, namespace, container, binary}`
  (the pod of `node` is then found with `Beamdash.Kubectl.find_pod/3`), or
  `:docker` (its container is found with `Beamdash.Docker.find_container/2`).
  """
  def route_to(node, server \\ __MODULE__) when is_atom(node),
    do: GenServer.call(server, {:route_to, node})

  @doc """
  `nil`, or while a lost connection is being tried again
  `%{node: node, attempt: n, error: reason | nil, next_at: DateTime.t()}`
  (`error` from the previous try).
  """
  def reconnecting(server \\ __MODULE__), do: GenServer.call(server, :reconnecting)

  @doc "Stops trying to reconnect."
  def stop_reconnect(server \\ __MODULE__), do: GenServer.call(server, :stop_reconnect)

  @doc """
  The attached node and the nodes it is connected to:
  `{:ok, %{this: node, visible: [node], hidden: [node]}}`, sorted, without
  beamdash's own node among the hidden ones.
  """
  def cluster_nodes(server \\ __MODULE__) do
    case status(server) do
      %{status: :connected, node: node} ->
        with {:ok, visible} <- rpc(node, :erlang, :nodes, [:visible]),
             {:ok, hidden} <- rpc(node, :erlang, :nodes, [:hidden]) do
          {:ok, %{this: node, visible: Enum.sort(visible), hidden: Enum.sort(hidden -- [node()])}}
        end

      _ ->
        {:error, :not_connected}
    end
  end

  @doc "Returns `%{status: :connected | :disconnected, node: node() | nil}`."
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @doc """
  Where the current connection came from: `nil` when disconnected, `:direct`
  for `connect/3`, or `{:kubectl, %{kubeconfig:, namespace:, pod:, container:}}`
  for `connect_via_kubectl/6` (`container` is `nil` for a single-container pod).
  """
  @spec source(GenServer.server()) ::
          nil
          | :direct
          | {:kubectl,
             %{
               kubeconfig: String.t() | nil,
               namespace: String.t(),
               pod: String.t(),
               container: String.t() | nil
             }}
  def source(server \\ __MODULE__), do: GenServer.call(server, :source)

  @doc "Subscribes the calling process to connection events (again: no-op)."
  def subscribe(server \\ __MODULE__), do: GenServer.call(server, {:subscribe, self()})

  @doc """
  Subscribes the calling process to the events of every connection that
  calls this, as `{:beamdash_target_event, event}`. Only the connection bar
  uses it: a page subscribed with `subscribe/1` gets its own connection's
  events alone, as `{:beamdash_target, event}`.
  """
  def subscribe_events(server \\ __MODULE__),
    do: GenServer.call(server, {:subscribe_events, self()})

  @doc "Stops the calling process receiving connection events from `server`."
  def unsubscribe(server \\ __MODULE__), do: GenServer.call(server, {:unsubscribe, self()})

  @doc "Subscribes the calling process to the steps of a kubectl connect (see the moduledoc)."
  def subscribe_connecting, do: Phoenix.PubSub.subscribe(Beamdash.PubSub, @connecting_topic)

  def processes(server \\ __MODULE__), do: call_agent(server, :processes, [])

  # Process maps repeat the same fields thousands of times. Compress only the
  # periodic samples so they don't monopolize a slow port-forward. Use the
  # existing agent and a fixed expression with no caller-supplied code.
  {:ok, tokens, _} =
    :erl_scan.string(~c"term_to_binary(beamdash_agent:processes(), [{compressed, 1}]).")

  {:ok, exprs} = :erl_parse.parse_exprs(tokens)
  @sample_exprs exprs

  @doc "Reads the same process rows as processes/1 for background snapshots."
  def sample_processes(server) do
    case status(server) do
      %{status: :connected, node: node} ->
        with {:ok, {:value, bin, _}} when is_binary(bin) <-
               rpc(node, :erl_eval, :exprs, [@sample_exprs, []]) do
          decode_sample(bin, node)
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_sample}
        end

      _ ->
        {:error, :not_connected}
    end
  end

  defp decode_sample(bin, node) do
    {:ok, :erlang.binary_to_term(bin, [:safe])}
  rescue
    # The first sample may contain registered names or modules not yet known
    # locally. Let normal distribution handle those atoms on the same node.
    ArgumentError -> rpc(node, :beamdash_agent, :processes, [])
  end

  @doc """
  The process list and the node's info in one call: `{:ok, {procs, info}}`.
  With `bytes?`, each process also has its `ets` and `binary` bytes (see
  `beamdash_agent:processes/1`), which cost more to read.
  """
  def process_list(server \\ __MODULE__, bytes? \\ false),
    do: call_agent(server, :process_list, [bytes?])

  def node_info(server \\ __MODULE__), do: call_agent(server, :node_info, [])

  @doc "What Observer's System tab shows (see `beamdash_agent:system_info/0`)."
  def system_info(server \\ __MODULE__), do: call_agent(server, :system_info, [])

  @doc """
  Memory, GC, reductions and mailbox details of one process (see
  `beamdash_agent:process_details/2`), or `{:ok, :undefined}` if it has
  exited. Queued messages are only fetched when there are at most
  `max_messages` of them.
  """
  def process_details(pid, max_messages \\ 100, server \\ __MODULE__) when is_pid(pid),
    do: call_agent(server, :process_details, [pid, max_messages])

  @doc "Force a garbage collection; returns `%{before: bytes, after: bytes}`."
  def garbage_collect(pid, server \\ __MODULE__) when is_pid(pid),
    do: call_agent(server, :garbage_collect, [pid])

  @doc """
  The node's primary logger level and each running application's level:
  `%{primary: level, apps: [{app, level | :default | :mixed}]}`, sorted by
  application (see `beamdash_agent:log_levels/0`).
  """
  def log_levels(server \\ __MODULE__), do: call_agent(server, :log_levels, [])

  @doc """
  Sets the logger level of every module of `app` on the node, or removes
  those module levels with `:default`. `{:ok, :ok}`, or `{:ok, {:error,
  reason}}` from the node.
  """
  def set_app_log_level(app, level, server \\ __MODULE__) when is_atom(app) and is_atom(level),
    do: call_agent(server, :log_set_app_level, [app, level])

  @doc """
  Each loaded application's modules on the node, `{:ok, [{app,
  [module]}]}` (see `beamdash_agent:module_apps/0`).
  """
  def module_apps(server \\ __MODULE__), do: call_agent(server, :module_apps, [])

  @doc """
  The supervisors of each named process registered on the node now,
  nearest first: `{:ok, [{name, [ancestor]}]}`, names as text (see
  `beamdash_agent:process_ancestors/1`).
  """
  def process_ancestors(names, server \\ __MODULE__) when is_list(names),
    do: call_agent(server, :process_ancestors, [names])

  @doc """
  Sets the node's primary logger level. `{:ok, :ok}`, or `{:ok, {:error,
  reason}}` from the node.
  """
  def set_primary_log_level(level, server \\ __MODULE__) when is_atom(level),
    do: call_agent(server, :log_set_primary_level, [level])

  @doc false
  def rpc(node, mod, fun, args, timeout \\ nil) do
    {:ok, :erpc.call(node, mod, fun, args, timeout || Settings.rpc_timeout())}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # RPCs run in the caller's process, so a slow target never blocks
  # the GenServer (or other LiveViews).
  defp call_agent(server, fun, args) do
    case status(server) do
      %{status: :connected, node: node} -> rpc(node, :beamdash_agent, fun, args)
      _ -> {:error, :not_connected}
    end
  end

  ## GenServer

  @impl true
  def init(opts) do
    clock = Keyword.get(opts, :clock, &clock/0)
    interval = Keyword.get(opts, :wake_check_ms, @wake_check_ms)
    Process.send_after(self(), :wake_check, interval)

    {:ok,
     %__MODULE__{
       auto_reconnect: Keyword.get(opts, :auto_reconnect, &Beamdash.Settings.auto_reconnect?/0),
       reconnect_delays: Keyword.get(opts, :reconnect_delays, @reconnect_delays),
       clock: clock,
       last_clock: clock.(),
       wake_check_ms: interval
     }}
  end

  @impl true
  def handle_call({:connect, _node_input, _cookie}, _from, %{pending: pending} = state)
      when pending != nil,
      do: {:reply, {:error, :already_connecting}, state}

  def handle_call({:connect, node_input, cookie}, _from, state) do
    state = state |> cancel_reconnect() |> drop_current(:reconnect)

    with {:ok, node} <- parse_node(node_input),
         {:ok, connection} <- establish({:direct, node, cookie}, self(), &no_progress/2, nil) do
      {:reply, {:ok, connection.info}, connected(state, connection)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:connect_kubectl, _kubeconfig, _namespace, _pod, _container, _binary},
        _from,
        %{pending: pending} = state
      )
      when pending != nil,
      do: {:reply, {:error, :already_connecting}, state}

  # The connection is made in a task, so the GenServer keeps answering status
  # calls (other pages' bars poll it) while kubectl runs; the reply goes out
  # when the task reports back.
  def handle_call({:connect_kubectl, kubeconfig, namespace, pod, container, binary}, from, state) do
    start_connect({:kubectl, kubeconfig, namespace, pod, container, binary}, nil, from, state)
  end

  def handle_call({:connect_docker, _container}, _from, %{pending: pending} = state)
      when pending != nil,
      do: {:reply, {:error, :already_connecting}, state}

  def handle_call({:connect_docker, container}, from, state) do
    start_connect({:docker, container}, nil, from, state)
  end

  def handle_call({:connect_saved_kubectl, _entry}, _from, %{pending: pending} = state)
      when pending != nil,
      do: {:reply, {:error, :already_connecting}, state}

  def handle_call({:connect_saved_kubectl, entry}, from, state) do
    params =
      {:kubectl, entry["kubeconfig"], entry["namespace"], entry["pod"], entry["container"],
       entry["binary"]}

    known =
      if entry["cookie"] == "",
        do: nil,
        else: {String.to_atom(entry["node"]), String.to_atom(entry["cookie"])}

    start_connect(params, known, from, state)
  end

  def handle_call(:cookie, _from, state), do: {:reply, state.cookie, state}

  def handle_call({:switch, _node}, _from, %{node: nil} = state),
    do: {:reply, {:error, :not_connected}, state}

  def handle_call({:switch, node}, _from, %{node: node} = state),
    do: {:reply, rpc(node, :beamdash_agent, :node_info, []), state}

  def handle_call(
        {:switch, node},
        from,
        %{params: {:kubectl, kubeconfig, namespace, _pod, container, binary}} = state
      ) do
    case Kubectl.find_pod(kubeconfig, namespace, node) do
      {:ok, {namespace, pod}} ->
        handle_call(
          {:connect_kubectl, kubeconfig, namespace, pod, container, binary},
          from,
          state
        )

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  # the container lookup runs in the connect task, not in this process
  # the current connection stays up until the lookup and connect have succeeded
  def handle_call({:switch, node}, from, %{params: {:docker, _container}, pending: nil} = state),
    do: start_connect({:docker_node, node}, nil, from, state, keep_current: true)

  def handle_call({:switch, _node}, _from, %{params: {:docker, _container}} = state),
    do: {:reply, {:error, :already_connecting}, state}

  def handle_call({:switch, node}, from, %{params: {:direct, _, current_cookie}} = state) do
    handle_call({:connect, node, cookie_to(state, node, current_cookie)}, from, state)
  end

  def handle_call({:route_to, _node}, _from, %{node: nil} = state),
    do: {:reply, {:error, :not_connected}, state}

  def handle_call({:route_to, node}, _from, %{params: {:direct, _, current_cookie}} = state),
    do: {:reply, {:direct, cookie_to(state, node, current_cookie)}, state}

  def handle_call(
        {:route_to, _node},
        _from,
        %{params: {:kubectl, kubeconfig, namespace, _pod, container, binary}} = state
      ),
      do: {:reply, {:kubectl, kubeconfig, namespace, container, binary}, state}

  def handle_call({:route_to, _node}, _from, %{params: {:docker, _container}} = state),
    do: {:reply, :docker, state}

  def handle_call(:disconnect, _from, %{pending: %{} = pending} = state) do
    # a switch keeps the old connection up while it connects, so drop that too
    publish_connecting(nil)
    state = %{state | pending: %{pending | cancelled: true}}
    {:reply, :ok, state |> cancel_reconnect() |> drop_current(:user)}
  end

  def handle_call(:disconnect, _from, state) do
    {:reply, :ok, state |> cancel_reconnect() |> drop_current(:user)}
  end

  def handle_call(:reconnecting, _from, %{reconnect: nil} = state), do: {:reply, nil, state}

  def handle_call(:reconnecting, _from, %{reconnect: r} = state),
    do: {:reply, Map.take(r, [:node, :attempt, :error, :next_at]), state}

  def handle_call(:stop_reconnect, _from, state), do: {:reply, :ok, cancel_reconnect(state)}

  def handle_call(:status, _from, %{node: nil} = state) do
    {:reply, %{status: :disconnected, node: nil}, state}
  end

  def handle_call(:status, _from, %{node: node} = state) do
    {:reply, %{status: :connected, node: node}, state}
  end

  def handle_call(:source, _from, state), do: {:reply, state.source, state}

  # once per process: the connection bar's hook and the page it is on run
  # in the same process and both subscribe
  def handle_call({:subscribe, pid}, _from, state) do
    if pid in Map.values(state.subscribers) do
      {:reply, :ok, state}
    else
      ref = Process.monitor(pid)
      {:reply, :ok, put_in(state.subscribers[ref], pid)}
    end
  end

  def handle_call({:subscribe_events, pid}, _from, state) do
    if pid in Map.values(state.event_subscribers) do
      {:reply, :ok, state}
    else
      ref = Process.monitor(pid)
      {:reply, :ok, put_in(state.event_subscribers[ref], pid)}
    end
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    case Enum.find(state.subscribers, fn {_ref, subscriber} -> subscriber == pid end) do
      {ref, _pid} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{state | subscribers: Map.delete(state.subscribers, ref)}}

      nil ->
        {:reply, :ok, state}
    end
  end

  # the cookie the attached node talks to `node` with (its own, unless set
  # per node), read before the connection to it is dropped
  defp cookie_to(state, node, current_cookie) do
    case rpc(state.node, :erlang, :get_cookie, [node]) do
      {:ok, cookie} when is_atom(cookie) and cookie != :nocookie -> cookie
      _ -> current_cookie
    end
  end

  @impl true
  def handle_info(:wake_check, state) do
    Process.send_after(self(), :wake_check, state.wake_check_ms)
    {mono, os} = now = state.clock.()
    {last_mono, last_os} = state.last_clock
    state = %{state | last_clock: now}

    if os - last_os - (mono - last_mono) > @wake_gap_ms,
      do: {:noreply, state |> cancel_reconnect() |> drop_current(:sleep)},
      else: {:noreply, state}
  end

  def handle_info({:nodedown, node}, %{node: node} = state) do
    Logger.info("beamdash: lost connection to #{node}")
    close_tunnel(state.tunnel)
    state = maybe_reconnect(state)
    notify(state, {:disconnected, :nodedown})
    {:noreply, %{state | node: nil, tunnel: nil, source: nil, params: nil, cookie: nil}}
  end

  def handle_info({:nodedown, _other}, state), do: {:noreply, state}

  def handle_info(
        {:connect_progress, ref, label, command},
        %{pending: %{ref: ref, cancelled: false}} = state
      ) do
    publish_connecting(%{label: label, command: command})
    {:noreply, state}
  end

  def handle_info({:connect_progress, _stale, _label, _command}, state), do: {:noreply, state}

  def handle_info({:connect_result, ref, result}, %{pending: %{ref: ref} = pending} = state) do
    Process.demonitor(pending.monitor, [:flush])
    state = %{state | pending: nil}
    publish_connecting(nil)

    case {result, pending.cancelled} do
      {{:ok, connection}, true} ->
        close_tunnel(connection.tunnel)
        Node.disconnect(connection.node)
        GenServer.reply(pending.from, {:error, :cancelled})
        {:noreply, state}

      {{:ok, connection}, false} ->
        # a switch kept the old connection up while it connected; drop it now
        # (a no-op for a connect that started with nothing connected), and
        # stop any reconnect a mid-switch nodedown scheduled for the old one
        state = state |> cancel_reconnect() |> drop_current(:reconnect)
        GenServer.reply(pending.from, {:ok, connection.info})
        {:noreply, connected(state, connection)}

      {{:error, _} = error, _} ->
        GenServer.reply(pending.from, error)
        {:noreply, state}
    end
  end

  # A result whose connect is no longer pending (it was superseded, say)
  # must not leave its node and tunnel up.
  def handle_info({:connect_result, _stale, result}, state) do
    undo_connection(result)
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, %{pending: %{pid: pid} = pending} = state) do
    GenServer.reply(pending.from, {:error, {:connect_failed, reason}})
    publish_connecting(nil)
    {:noreply, %{state | pending: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply,
     %{
       state
       | subscribers: Map.delete(state.subscribers, ref),
         event_subscribers: Map.delete(state.event_subscribers, ref)
     }}
  end

  # a kubectl port-forward died (cluster hiccup, pod restart): treat it the
  # same as the distribution link itself going down, instead of waiting for
  # net_kernel's own, much slower, tick timeout to notice.
  def handle_info({port, {:exit_status, _status}}, %{tunnel: tunnel} = state)
      when is_struct(tunnel, Kubectl.Tunnel) and
             (port == tunnel.epmd_port or port == tunnel.dist_port) do
    Logger.warning("beamdash: lost the kubectl port-forward to #{inspect(state.node)}")
    {:noreply, state |> maybe_reconnect() |> drop_current(:tunnel_failed)}
  end

  # A closed or superseded port-forward can report its exit after the
  # tunnel was cleared or a new connection was established.
  def handle_info({port, {:exit_status, _status}}, state) when is_port(port),
    do: {:noreply, state}

  def handle_info({:reconnect_try, ref}, %{reconnect: %{ref: ref} = r} = state) do
    if state.auto_reconnect.() do
      owner = self()

      {:ok, _} =
        Task.start(fn ->
          deliver(
            owner,
            {:reconnect_result, ref, establish(r.params, owner, &no_progress/2, nil)}
          )
        end)

      {:noreply, state}
    else
      {:noreply, %{state | reconnect: nil}}
    end
  end

  def handle_info({:reconnect_try, _stale}, state), do: {:noreply, state}

  def handle_info(
        {:reconnect_result, ref, {:ok, connection}},
        %{reconnect: %{ref: ref} = r} = state
      ) do
    if tunnel_alive?(connection.tunnel) do
      Logger.info("beamdash: reconnected to #{connection.node}")
      {:noreply, connected(%{state | reconnect: nil}, connection)}
    else
      close_tunnel(connection.tunnel)
      if connection.node != state.node, do: Node.disconnect(connection.node)

      {:noreply,
       %{
         state
         | reconnect: schedule_try(%{r | attempt: r.attempt + 1, error: :tunnel_failed}, state)
       }}
    end
  end

  def handle_info(
        {:reconnect_result, ref, {:error, reason}},
        %{reconnect: %{ref: ref} = r} = state
      ) do
    {:noreply,
     %{state | reconnect: schedule_try(%{r | attempt: r.attempt + 1, error: reason}, state)}}
  end

  # a try that finished after the user connected, disconnected or stopped
  # it: undo what it set up, unless it reached the node now attached
  def handle_info({:reconnect_result, _stale, {:ok, connection}}, state) do
    close_tunnel(connection.tunnel)
    if connection.node != state.node, do: Node.disconnect(connection.node)
    {:noreply, state}
  end

  def handle_info({:reconnect_result, _stale, {:error, _}}, state), do: {:noreply, state}

  # kubectl prints more than the one "Forwarding from" line `Kubectl`
  # already waited for (one per address family); nothing else we read a
  # port-forward's stdout for, so any further output from it is ignored.
  def handle_info({port, {:data, _data}}, state) when is_port(port) do
    {:noreply, state}
  end

  ## Helpers

  defp tunnel_alive?(nil), do: true
  defp tunnel_alive?(%Docker.Route{}), do: true

  defp tunnel_alive?(%Kubectl.Tunnel{epmd_port: epmd, dist_port: dist}) do
    Port.info(epmd) != nil and Port.info(dist) != nil
  end

  # Makes the connection `params` describes: `{:direct, node, cookie}` or
  # `{:kubectl, kubeconfig, namespace, pod, container, binary}`. Run in a task
  # for kubectl: its port-forwards are then handed to `owner`, which watches
  # them. `progress` is called as `progress.(label, command)` at each step.
  # `known` is the `{node, cookie}` saved for a kubectl connection, or nil.
  defp establish({:direct, node, cookie} = params, _owner, _progress, _known) do
    with {:ok, info} <- attach(node, cookie),
         do:
           {:ok,
            %{
              node: node,
              info: info,
              tunnel: nil,
              cookie: cookie,
              source: :direct,
              params: params
            }}
  end

  defp establish(
         {:kubectl, kubeconfig, namespace, pod, container, binary} = params,
         owner,
         progress,
         known
       ) do
    kubectl =
      Kubectl.connect(kubeconfig, namespace, pod, container, binary,
        progress: progress,
        known: known
      )

    case refuse_connected(kubectl) |> abandon_if_gone(owner) do
      {:ok, %{node: node, cookie: cookie, tunnel: tunnel}} ->
        progress.("Connecting to #{node}", nil)

        case attach_safely(node, cookie) do
          {:ok, info} ->
            source =
              {:kubectl,
               %{
                 kubeconfig: kubeconfig,
                 namespace: namespace,
                 pod: pod,
                 container: if(container in [nil, ""], do: nil, else: container)
               }}

            {:ok,
             %{
               node: node,
               info: info,
               tunnel: tunnel,
               cookie: cookie,
               source: source,
               params: params
             }}

          {:error, {:node_name_in_use, _node}} = error ->
            # the same clash: a fresh read of the pod would not change it
            Kubectl.close(tunnel)
            error

          {:error, {:name_domain_conflict, _, _, _}} = error ->
            # reading the pod again would not help: the clash is with what
            # beamdash is connected to, not with the saved details
            Kubectl.close(tunnel)
            error

          {:error, _} when known != nil ->
            # the saved cookie or node name was refused: read them from the pod again
            close_tunnel(tunnel)
            establish(params, owner, progress, nil) |> saved_pod_unavailable()

          {:error, _} = error ->
            close_tunnel(tunnel)
            error
        end

      {:error, {:already_connected, _node}} = error ->
        error

      {:error, {:node_name_in_use, _node}} = error ->
        error

      {:error, reason} when known != nil ->
        {:error, {:saved_pod_unavailable, reason}}

      {:error, _} = error ->
        error
    end
  end

  defp establish({:docker_node, node}, owner, progress, known) do
    case Docker.find_container(node) do
      {:ok, container} -> establish({:docker, container}, owner, progress, known)
      {:error, _} = error -> error
    end
  end

  defp establish({:docker, container} = params, _owner, progress, _known) do
    case refuse_connected(Docker.connect(container, progress: progress)) do
      {:ok, %{node: node, cookie: cookie, route: route}} ->
        progress.("Connecting to #{node}", nil)

        case attach_safely(node, cookie) do
          {:ok, info} ->
            {:ok,
             %{
               node: node,
               info: info,
               tunnel: route,
               cookie: cookie,
               source: {:docker, %{container: container}},
               params: params
             }}

          {:error, _} = error ->
            Docker.close(route)
            error
        end

      {:error, _} = error ->
        error
    end
  end

  defp saved_pod_unavailable({:error, reason}), do: {:error, {:saved_pod_unavailable, reason}}
  defp saved_pod_unavailable(ok), do: ok

  # a second tunnel to a node already connected here would share its link, so
  # refuse it. A Docker connect is refused before it writes its route (see
  # Beamdash.Docker.connect/2), so an existing connection's route is kept.
  defp refuse_connected({:ok, %{node: node} = found} = result) do
    if node in Node.list(:connected) do
      close_tunnel(found[:tunnel])
      {:error, {:already_connected, node}}
    else
      result
    end
  end

  defp refuse_connected(other), do: other

  # the ports now belong to the GenServer, so a crash here must still close them
  defp attach_safely(node, cookie) do
    attach(node, cookie)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp start_connect(params, known, from, state, opts \\ []) do
    state = state |> cancel_reconnect()
    state = if opts[:keep_current], do: state, else: drop_current(state, :reconnect)
    owner = self()
    ref = make_ref()
    progress = fn label, command -> send(owner, {:connect_progress, ref, label, command}) end

    {:ok, pid} =
      Task.start(fn ->
        deliver(owner, {:connect_result, ref, establish(params, owner, progress, known)})
      end)

    pending = %{ref: ref, from: from, pid: pid, monitor: Process.monitor(pid), cancelled: false}
    {:noreply, %{state | pending: pending}}
  end

  defp no_progress(_label, _command), do: :ok

  # Hands a connect's result to its Target. The Target can have been stopped
  # while the connect ran (pruned or discarded), and then nothing takes the
  # result: the node and its route are undone here, so they don't stay up.
  defp deliver(owner, message) do
    if Process.alive?(owner),
      do: send(owner, message),
      else: undo_connection(elem(message, 2))
  end

  # A direct connection is left connected: nothing here can tell whether
  # another Target has the node now. A Docker or kubectl node is only ever held by the
  # connection that made its route, so it is safe to drop.
  defp undo_connection({:ok, %{node: node, tunnel: tunnel}}) when tunnel != nil do
    Node.disconnect(node)
    close_tunnel(tunnel)
  end

  defp undo_connection(_), do: :ok

  # The Target can be stopped while its tunnel was being opened. Then nothing
  # takes the tunnel over, so it is closed here instead of handed over.
  # The ports are handed over to the Target here, so that they outlive the
  # connect task. If the Target is gone, or a forward already died, nothing
  # can take the tunnel over, so it is closed instead.
  defp abandon_if_gone({:ok, %{tunnel: tunnel}} = result, owner) do
    cond do
      owner == self() ->
        result

      not Process.alive?(owner) ->
        close_tunnel(tunnel)
        {:error, :cancelled}

      hand_over(tunnel, owner) == :ok ->
        result

      true ->
        close_tunnel(tunnel)
        {:error, :tunnel_failed}
    end
  end

  defp abandon_if_gone(error, _owner), do: error

  defp hand_over(tunnel, owner) do
    for port <- [tunnel.epmd_port, tunnel.dist_port] do
      Port.connect(port, owner)
      Process.unlink(port)
    end

    :ok
  rescue
    ArgumentError -> :error
  end

  # What a connection opened to reach its node: a kubectl tunnel, a Docker
  # route, or nil for a direct one.
  defp close_tunnel(%Docker.Route{} = route), do: Docker.close(route)
  defp close_tunnel(tunnel), do: Kubectl.close(tunnel)

  defp attach(node, cookie) do
    with :ok <- ensure_distributed(node),
         :ok <- put_cookie(node, cookie),
         :ok <- hidden_connect(node),
         :ok <- load_agent(node),
         do: rpc(node, :beamdash_agent, :node_info, [])
  end

  defp connected(state, connection) do
    true = Node.monitor(connection.node, true)
    remember_pid_index(connection.node)
    notify(state, {:connected, connection.node})

    %{
      state
      | node: connection.node,
        tunnel: connection.tunnel,
        source: connection.source,
        params: connection.params,
        cookie: connection.cookie
    }
  end

  # Starts trying the lost connection again, when the setting is on.
  defp maybe_reconnect(%{params: nil} = state), do: state

  defp maybe_reconnect(state) do
    if state.auto_reconnect.() do
      r = %{ref: make_ref(), params: state.params, node: state.node, attempt: 1, error: nil}
      %{state | reconnect: schedule_try(r, state)}
    else
      state
    end
  end

  defp schedule_try(r, state) do
    delays = state.reconnect_delays
    delay = Enum.at(delays, r.attempt - 1, List.last(delays))
    Process.send_after(self(), {:reconnect_try, r.ref}, delay)
    Map.put(r, :next_at, DateTime.add(DateTime.utc_now(), delay, :millisecond))
  end

  # a try still running reports with the old ref and is undone
  defp cancel_reconnect(state), do: %{state | reconnect: nil}

  defp clock, do: {System.monotonic_time(:millisecond), System.os_time(:millisecond)}

  defp drop_current(%{node: nil} = state, _reason), do: state

  defp drop_current(%{node: node} = state, reason) do
    # After a sleep the node is unreachable, and each rpc would wait out its
    # timeout here, blocking every call to this process.
    if reason != :sleep, do: clean_node(node)
    Node.monitor(node, false)
    Node.disconnect(node)
    close_tunnel(state.tunnel)
    notify(state, {:disconnected, reason})
    %{state | node: nil, tunnel: nil, source: nil, params: nil, cookie: nil}
  end

  defp clean_node(node) do
    # Remove the trace agent's crash-report handler (installed by
    # Beamdash.Crashes) while we can still reach the node; left behind, it
    # would keep sending to our pid and make the target try to reconnect.
    rpc(node, :error_logger, :delete_report_handler, [:beamdash_trace_agent])
    # Likewise switch off sys:trace on every process Beamdash.SysTracer
    # traced (the collector there would do it anyway once we are gone).
    rpc(node, :beamdash_agent, :sys_trace_stop_all, [])
    # and remove the log handler Beamdash.Logs streams from
    rpc(node, :beamdash_agent, :log_detach, [])
    # and stop a profile that is running
    rpc(node, :beamdash_agent, :tprof_stop, [])
  end

  defp notify(state, event) do
    Enum.each(state.subscribers, fn {_ref, pid} -> send(pid, {:beamdash_target, event}) end)

    Enum.each(state.event_subscribers, fn {_ref, pid} ->
      send(pid, {:beamdash_target_event, event})
    end)
  end

  defp publish_connecting(step),
    do:
      Phoenix.PubSub.broadcast(
        Beamdash.PubSub,
        @connecting_topic,
        {:beamdash_connecting, self(), step}
      )

  @doc """
  Rewrites a pid string as printed *on the target* (`"<0.86.0>"`, what
  the trace agent sends) into the form pids from that node take here
  (`"<25516.86.0>"`), so the same process reads the same everywhere in
  the UI.
  """
  def localize_pid(pid_string, node) when is_binary(pid_string) do
    case :persistent_term.get({__MODULE__, :pid_index, node}, nil) do
      nil -> pid_string
      index -> String.replace(pid_string, ~r/^<0\./, "<#{index}.")
    end
  end

  def localize_pid(other, _node), do: other

  @doc """
  The pid a page or link names as this VM writes it (`"<25516.86.0>"`,
  `Beamdash.Format.pid/2`), or `nil` when the text isn't a pid.

  The first number is this VM's index for the process's node, and it only
  holds while that connection lasts: a link saved or a page opened before
  the node was reconnected names an index that is gone, which
  `:erlang.list_to_pid/1` refuses. The pid is then rebuilt on `node` (the
  attached node) from the other two numbers, which are the process's own.
  """
  @spec parse_pid(term(), node() | nil) :: pid() | nil
  def parse_pid(text, node) when is_binary(text) do
    case Regex.run(~r/^<\d+\.(\d+)\.(\d+)>$/, text) do
      [_, id, serial] ->
        try do
          :erlang.list_to_pid(String.to_charlist(text))
        rescue
          ArgumentError -> rebuild_pid(node, id, serial)
        end

      nil ->
        nil
    end
  end

  def parse_pid(_text, _node), do: nil

  defp rebuild_pid(nil, _id, _serial), do: nil

  defp rebuild_pid(node, id, serial) do
    case rpc(node, :erlang, :list_to_pid, [String.to_charlist("<0.#{id}.#{serial}>")]) do
      {:ok, pid} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  # The node index this VM gives the target's pids: read it off the
  # target's init process.
  defp remember_pid_index(node) do
    with {:ok, pid} when is_pid(pid) <- rpc(node, :erlang, :whereis, [:init]),
         [_, index] <- Regex.run(~r/^<(\d+)\./, List.to_string(:erlang.pid_to_list(pid))) do
      :persistent_term.put({__MODULE__, :pid_index, node}, index)
    end
  end

  @doc false
  def parse_node(input) when is_binary(input) do
    case String.trim(input) do
      "" ->
        {:error, :empty_node_name}

      name ->
        if String.contains?(name, "@") do
          {:ok, String.to_atom(name)}
        else
          {:ok, host} = :inet.gethostname()
          {:ok, String.to_atom("#{name}@#{host}")}
        end
    end
  end

  def parse_node(node) when is_atom(node), do: {:ok, node}

  # A VM runs either short or long node names, and Erlang's stock carrier
  # refuses a target of the other kind ("System running to use fully
  # qualified hostnames"). How we deal with that depends on how beamdash
  # was started.
  #
  # Started with `make run`, the VM uses our own carrier, beamdash_dist
  # (src/beamdash_dist.erl), which dials every target with the mode its
  # own name needs. Then we simply run long-named and never switch, and a
  # short-named gateway pod and a long-named pace-keeper pod can be open
  # at the same time.
  #
  # Started without it (plain `mix phx.server`), we pick long names for a
  # dotted host or IP and short names otherwise (a kubectl-discovered
  # node's host is usually the pod name, never dotted). Distribution stays
  # up across connects, and when a target needs the other mode and nothing
  # is connected, we restart it in that mode. When something is still
  # connected (another connection in the sidebar), restarting would
  # silently drop all of those connections: the other pages would lose
  # their node, and the new node would end up connected at the VM level
  # with no page tracking it. So in that case we refuse and tell the user
  # which connections are in the way.
  defp ensure_distributed(target) do
    if mixed_name_modes?() do
      if Node.alive?(), do: :ok, else: start_distributed(:longnames)
    else
      ensure_distributed_in_mode(target)
    end
  end

  defp ensure_distributed_in_mode(target) do
    [_, host] = target |> Atom.to_string() |> String.split("@", parts: 2)
    mode = if String.contains?(host, "."), do: :longnames, else: :shortnames

    cond do
      not Node.alive?() -> start_distributed(mode)
      current_name_domain() == mode -> :ok
      true -> switch_name_domain(target, mode)
    end
  end

  @doc """
  Tells whether this VM was started with beamdash's own distribution
  carrier (`-proto_dist beamdash`, which `make run` passes), so that it
  can be connected to short- and long-named nodes at the same time.
  """
  def mixed_name_modes? do
    case :init.get_argument(:proto_dist) do
      {:ok, [[~c"beamdash" | _] | _]} -> true
      _ -> false
    end
  end

  defp switch_name_domain(target, mode) do
    case Node.list(:connected) do
      [] -> restart_distributed(mode)
      connected -> {:error, {:name_domain_conflict, target, mode, connected}}
    end
  end

  defp current_name_domain do
    case :net_kernel.get_state() do
      %{name_domain: name_domain} -> name_domain
      _ -> nil
    end
  end

  # `:net_kernel.stop/0` only works on distribution started dynamically
  # (`Node.start/2`, what `start_distributed/1` below does); started
  # statically (`-sname`/`-name`, e.g. `iex --sname beamdash -S mix
  # phx.server`) it refuses with `{:error, :not_allowed}` — nothing to do
  # but report it, since restarting the whole VM is out of our hands.
  defp restart_distributed(mode) do
    case :net_kernel.stop() do
      :ok -> start_distributed(mode)
      {:error, reason} -> {:error, {:distribution_mode_locked, reason}}
    end
  end

  defp start_distributed(mode) do
    # Long names: use 127.0.0.1 as our own host rather than this
    # machine's hostname, which `:longnames` otherwise appends and
    # requires to resolve (it rarely does, e.g. over a kubectl tunnel to
    # a pod whose address is unrelated to this machine's actual name).
    # Same workaround as hot_load_via_portforward.exs's `run/4`.
    name =
      case mode do
        :longnames -> :"beamdash_#{System.unique_integer([:positive])}@127.0.0.1"
        :shortnames -> :"beamdash_#{System.unique_integer([:positive])}"
      end

    case Node.start(name, mode) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      {:error, reason} -> {:error, {:distribution_failed, reason}}
    end
  end

  defp put_cookie(_node, cookie) when cookie in [nil, ""], do: :ok

  defp put_cookie(node, cookie) when is_atom(cookie) do
    true = Node.set_cookie(node, cookie)
    :ok
  end

  defp put_cookie(node, cookie) when is_binary(cookie) do
    true = Node.set_cookie(node, cookie |> String.trim() |> String.to_atom())
    :ok
  end

  defp hidden_connect(node) do
    case :net_kernel.hidden_connect_node(node) do
      true -> :ok
      false -> {:error, :connect_failed}
      :ignored -> {:error, :not_distributed}
    end
  end

  @agent_modules [:beamdash_agent, :beamdash_trace_agent]

  defp load_agent(node) do
    result =
      Enum.reduce_while(@agent_modules, :ok, fn mod, :ok ->
        case AgentLoader.ensure_loaded(node, &rpc/4, mod) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with {:error, _} <- result, do: Node.disconnect(node)
    result
  end
end
