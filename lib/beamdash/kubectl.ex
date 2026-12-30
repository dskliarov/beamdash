defmodule Beamdash.Kubectl do
  @moduledoc """
  Connects to a node running in a Kubernetes pod, when it is not reachable
  the way `Beamdash.Target`'s direct connect expects (the node's advertised
  address is normally its pod IP, which `kubectl port-forward` does not make
  routable, since Erlang distribution connects to that address directly
  rather than doing a hostname lookup).

  Given a cluster (a kubeconfig file, see `list_kubeconfigs/1`), a
  namespace, a pod, the container to run commands in (`list_containers/4`
  lists them; pods with more than one container otherwise default to
  whichever `kubectl exec` picks, which is not necessarily the one running
  the release) and a release binary in it (`list_binaries/5` lists them from
  the release root of the BEAM running there, or `/app/bin`), `connect/6`:

    1. reads the node name and distribution cookie off the pod with
       `kubectl exec ... <binary> rpc "..."` (Mix releases) or
       `<binary> eval "..."` (relx/rebar3 releases), which goes through the
       Kubernetes API server rather than node distribution, so it needs no
       tunnel and works before one exists;
    2. forwards epmd (`kubectl port-forward ... <local>:4369`) to discover
       the node's distribution port;
    3. forwards that distribution port the same way;
    4. routes the node to the local end of that tunnel with
       `Beamdash.EpmdRoutes` (which installs `:beamdash_epmd` as this VM's
       EPMD module, see ERTS "Alternative Node Discovery"), so
       `Beamdash.Target`'s own `hidden_connect_node/1` reaches it over the
       tunnel instead of trying the pod's real address.

  `close/1` tears the tunnel down: kills both `kubectl port-forward`
  processes (`Port.close/1` alone would leave them running, since kubectl
  does not notice its stdin pipe closing) and forgets the node's route, so
  `:beamdash_epmd` falls back to normal lookups for it.

  `Beamdash.Target` owns the connect/disconnect lifecycle; this module only
  knows how to open and close one tunnel.
  """

  @epmd_port 4369
  @release_bin_dir "/app/bin"

  # Prints the executables in `<root>/bin` for each release root: the `-root`
  # of every BEAM running in the container (a release's own root, wherever it
  # is installed), plus /app for Mix release images. Roots with `bin/erlc` are
  # a plain OTP install rather than a release, so they are skipped.
  @list_binaries_script """
  { for f in /proc/[0-9]*/cmdline; do tr '\\000' '\\n' < "$f" 2>/dev/null | sed -n '/^-root$/{n;p;q;}'; done; echo /app; } | sort -u | while read -r r; do [ -e "$r/bin/erlc" ] && continue; for b in "$r"/bin/*; do [ -f "$b" ] && [ -x "$b" ] && echo "$b"; done; done; true
  """
  @kubectl_timeout 30_000
  @forward_wait_attempts 40
  @forward_wait_interval 500

  defmodule Tunnel do
    @moduledoc false
    defstruct [:epmd_port, :dist_port, :node, :dist_local, :epmd_os_pid, :dist_os_pid]
  end

  @doc """
  Kubeconfig files under `dir` (default `Beamdash.Settings.kubeconfig_dir/0`,
  `~/.kube` unless changed in Settings), one per cluster, so the UI can
  offer a cluster picker instead of relying on an externally-set
  KUBECONFIG/current-context. Matches `.yaml`/`.yml` files plus kubectl's
  default extensionless `config`.
  """
  @spec list_kubeconfigs(String.t()) ::
          {:ok, [%{name: String.t(), path: String.t()}]} | {:error, term()}
  def list_kubeconfigs(dir \\ Beamdash.Settings.kubeconfig_dir()) do
    case File.ls(dir) do
      {:ok, files} ->
        {:ok,
         files
         |> Enum.filter(&(&1 == "config" or String.ends_with?(&1, [".yaml", ".yml"])))
         |> Enum.sort()
         |> Enum.map(&%{name: cluster_name(&1), path: Path.join(dir, &1)})}

      {:error, reason} ->
        {:error, {:kubeconfig_list_failed, reason}}
    end
  end

  @doc """
  Pods in `namespace`, so the user can pick one from a list instead of
  typing it.
  """
  @spec list_pods(String.t() | nil, String.t(), (list(String.t()) -> {binary(), integer()})) ::
          {:ok, [String.t()]} | {:error, term()}
  def list_pods(kubeconfig, namespace, exec \\ &run_kubectl/1) do
    with {:ok, base} <- cluster_args(kubeconfig, exec) do
      case exec.(
             base ++ ["get", "pods", "-n", namespace, "-o", "jsonpath={.items[*].metadata.name}"]
           ) do
        {output, 0} ->
          {:ok, output |> String.trim() |> String.split(~r/\s+/, trim: true)}

        {output, status} ->
          {:error, {:pod_list_failed, {status, String.trim(output)}}}
      end
    end
  catch
    kind, reason -> {:error, {:pod_list_failed, {kind, reason}}}
  end

  @doc """
  The `{namespace, pod}` running `node`, so a connection can move to a peer
  of the attached pod's node. `node`'s host is matched against the pods in
  `namespace` by pod IP, or by its first DNS label against the pod's name
  or `spec.hostname` (StatefulSet pods are `<pod>.<service>.<namespace>.svc...`,
  and that namespace is searched instead of `namespace` when present).
  """
  @spec find_pod(String.t() | nil, String.t(), node(), (list(String.t()) -> {binary(), integer()})) ::
          {:ok, {String.t(), String.t()}} | {:error, term()}
  def find_pod(kubeconfig, namespace, node, exec \\ &run_kubectl/1) do
    host = node |> Atom.to_string() |> String.split("@", parts: 2) |> List.last()
    [label | rest] = String.split(host, ".")
    namespace = dns_namespace(rest) || namespace

    args =
      kubeconfig_args(kubeconfig) ++
        [
          "get",
          "pods",
          "-n",
          namespace,
          "-o",
          ~s|jsonpath={range .items[*]}{.metadata.name} {.status.podIP} {.spec.hostname}{"\\n"}{end}|
        ]

    case exec.(args) do
      {output, 0} ->
        pods = for line <- String.split(output, "\n", trim: true), do: String.split(line)

        case Enum.find(pods, fn [name | more] -> host in more or label in [name | more] end) do
          [name | _] -> {:ok, {namespace, name}}
          nil -> {:error, {:pod_not_found, node, namespace}}
        end

      {output, status} ->
        {:error, {:pod_list_failed, {status, String.trim(output)}}}
    end
  catch
    kind, reason -> {:error, {:pod_list_failed, {kind, reason}}}
  end

  defp dns_namespace([_service, namespace, "svc" | _]), do: namespace
  defp dns_namespace(_), do: nil

  @doc """
  The image of `container` in `pod`, or of the only container when `container`
  is nil. The image is what identifies an application across pods.
  """
  @spec pod_image(String.t() | nil, String.t(), String.t(), String.t() | nil, (list(String.t()) ->
                                                                                 {binary(),
                                                                                  integer()})) ::
          {:ok, String.t()} | {:error, term()}
  def pod_image(kubeconfig, namespace, pod, container, exec \\ &run_kubectl/1) do
    selector = if container, do: ~s|[?(@.name=="#{container}")]|, else: "[*]"

    args =
      kubeconfig_args(kubeconfig) ++
        [
          "-n",
          namespace,
          "get",
          "pod",
          pod,
          "-o",
          "jsonpath={.spec.containers#{selector}.image}"
        ]

    case exec.(args) do
      {output, 0} ->
        case String.trim(output) do
          "" -> {:error, {:image_lookup_failed, :no_image}}
          image -> {:ok, image}
        end

      {output, status} ->
        {:error, {:image_lookup_failed, {status, String.trim(output)}}}
    end
  catch
    kind, reason -> {:error, {:image_lookup_failed, {kind, reason}}}
  end

  @doc """
  The repository of an image: the image without its digest and its tag. A
  colon only starts a tag after the last `/`, so a registry port is kept.
  """
  @spec image_repository(String.t()) :: String.t()
  def image_repository(image) do
    [name | _] = String.split(image, "@", parts: 2)
    {path, [last]} = name |> String.split("/") |> Enum.split(-1)
    [repo | _] = String.split(last, ":", parts: 2)
    Enum.join(path ++ [repo], "/")
  end

  @doc """
  Namespaces in the cluster `kubeconfig` points at, offered as suggestions
  in the namespace field (a cluster whose RBAC forbids listing them gives
  an error; the field then just takes the typed name).
  """
  @spec list_namespaces(String.t() | nil, (list(String.t()) -> {binary(), integer()})) ::
          {:ok, [String.t()]} | {:error, term()}
  def list_namespaces(kubeconfig, exec \\ &run_kubectl/1) do
    with {:ok, context} <- cluster_context(kubeconfig, exec) do
      args =
        kubeconfig_args(kubeconfig) ++
          context_args(context) ++
          [
            "--request-timeout=5s",
            "get",
            "namespaces",
            "-o",
            "jsonpath={.items[*].metadata.name}"
          ]

      case exec.(args) do
        {output, 0} ->
          {:ok, output |> String.trim() |> String.split(~r/\s+/, trim: true)}

        {output, status} ->
          {:error, {:namespace_list_failed, {status, String.trim(output)}}}
      end
    end
  catch
    kind, reason -> {:error, {:namespace_list_failed, {kind, reason}}}
  end

  # The cluster picked in the UI is passed to kubectl as --context, so the
  # kubeconfig file is only read, never rewritten. A file with no context of
  # that name (a multi-cluster `config`) uses its own current context.
  defp cluster_context(nil, _exec), do: {:ok, nil}
  defp cluster_context("", _exec), do: {:ok, nil}

  defp cluster_context(kubeconfig, exec) do
    name = cluster_name(kubeconfig)

    with {:ok, names} <- context_names(kubeconfig, exec) do
      {:ok, if(name in names, do: name)}
    end
  end

  defp context_names(kubeconfig, exec) do
    case exec.(kubeconfig_args(kubeconfig) ++ ["config", "get-contexts", "-o", "name"]) do
      {output, 0} -> {:ok, String.split(output, "\n", trim: true)}
      {output, status} -> {:error, {:context_list_failed, {status, String.trim(output)}}}
    end
  catch
    kind, reason -> {:error, {:context_list_failed, {kind, reason}}}
  end

  defp context_args(nil), do: []
  defp context_args(name), do: ["--context", name]

  defp cluster_args(nil, _exec), do: {:ok, []}

  defp cluster_args(kubeconfig, exec) do
    with {:ok, context} <- cluster_context(kubeconfig, exec),
         do: {:ok, kubeconfig_args(kubeconfig) ++ context_args(context)}
  end

  defp cluster_name(path), do: path |> Path.basename() |> Path.rootname()

  @doc """
  Containers in `pod` (`connect/6` and `list_binaries/5` need one to pick
  which container `kubectl exec` runs in; pods with a single container
  don't need this at all, `kubectl exec` defaults to it on its own).
  """
  @spec list_containers(
          String.t() | nil,
          String.t(),
          String.t(),
          (list(String.t()) -> {binary(), integer()})
        ) ::
          {:ok, [String.t()]} | {:error, term()}
  def list_containers(kubeconfig, namespace, pod, exec \\ &run_kubectl/1) do
    with {:ok, base} <- cluster_args(kubeconfig, exec) do
      args =
        base ++
          ["get", "pod", "-n", namespace, pod, "-o", "jsonpath={.spec.containers[*].name}"]

      case exec.(args) do
        {output, 0} ->
          {:ok, output |> String.trim() |> String.split(~r/\s+/, trim: true)}

        {output, status} ->
          {:error, {:container_list_failed, {status, String.trim(output)}}}
      end
    end
  catch
    kind, reason -> {:error, {:container_list_failed, {kind, reason}}}
  end

  @doc """
  What kubectl reports about `pod`: its phase, node, IP, owner and conditions,
  each container with its image, the image digest it runs, readiness,
  restarts, state and resources, and the events `kubectl describe` lists for
  the pod, newest first.
  """
  @spec pod_info(
          String.t() | nil,
          String.t(),
          String.t(),
          (list(String.t()) -> {binary(), integer()})
        ) :: {:ok, map()} | {:error, term()}
  def pod_info(kubeconfig, namespace, pod, exec \\ &run_kubectl/1) do
    with {:ok, base} <- cluster_args(kubeconfig, exec),
         {:ok, pod_json} <-
           get_json(exec, base ++ ["get", "pod", pod, "-n", namespace, "-o", "json"], :pod_failed),
         {:ok, events_json} <-
           get_json(
             exec,
             base ++
               [
                 "get",
                 "events",
                 "-n",
                 namespace,
                 "--field-selector",
                 "involvedObject.kind=Pod,involvedObject.name=#{pod}",
                 "-o",
                 "json"
               ],
             :events_failed
           ) do
      {:ok, pod_summary(pod_json, events_json)}
    end
  catch
    kind, reason -> {:error, {:pod_failed, {kind, reason}}}
  end

  defp get_json(exec, args, tag) do
    case exec.(args) do
      {output, 0} ->
        case Jason.decode(output) do
          {:ok, json} -> {:ok, json}
          {:error, _} -> {:error, {tag, :invalid_json}}
        end

      {output, status} ->
        {:error, {tag, {status, String.trim(output)}}}
    end
  end

  defp pod_summary(pod, events_json) do
    status = pod["status"] || %{}
    spec = pod["spec"] || %{}
    statuses = Map.new(status["containerStatuses"] || [], &{&1["name"], &1})
    owner = List.first(get_in(pod, ["metadata", "ownerReferences"]) || [])

    events =
      events_json
      |> Map.get("items", [])
      |> Enum.map(&event/1)
      |> Enum.sort_by(& &1.last_seen, :desc)

    %{
      phase: status["phase"],
      node: spec["nodeName"],
      ip: status["podIP"],
      host_ip: status["hostIP"],
      host_network: spec["hostNetwork"] == true,
      started: status["startTime"],
      owner: owner && "#{owner["kind"]}/#{owner["name"]}",
      conditions:
        for(
          c <- status["conditions"] || [],
          do: %{type: c["type"], status: c["status"], reason: c["reason"]}
        ),
      containers:
        for(
          c <- spec["containers"] || [],
          do: container(c, Map.get(statuses, c["name"], %{}), events)
        ),
      events: events
    }
  end

  defp container(spec, status, events) do
    %{
      name: spec["name"],
      image: spec["image"],
      image_id: status["imageID"],
      ready: status["ready"] == true,
      restarts: status["restartCount"] || 0,
      state: state(status["state"]),
      requests: get_in(spec, ["resources", "requests"]) || %{},
      limits: get_in(spec, ["resources", "limits"]) || %{},
      ports: for(p <- spec["ports"] || [], do: port(p)),
      liveness: probe(spec["livenessProbe"], "Liveness", spec["name"], events),
      readiness: probe(spec["readinessProbe"], "Readiness", spec["name"], events)
    }
  end

  defp port(p) do
    %{
      name: p["name"],
      container_port: p["containerPort"],
      host_port: p["hostPort"],
      protocol: p["protocol"] || "TCP"
    }
  end

  defp probe(nil, _kind, _container, _events), do: nil

  defp probe(p, kind, container, events) do
    %{
      action: action(p),
      initial_delay: p["initialDelaySeconds"] || 0,
      period: p["periodSeconds"] || 10,
      failure_threshold: p["failureThreshold"] || 3,
      failures: probe_failures(events, container, kind)
    }
  end

  defp action(%{"httpGet" => h}), do: "GET #{h["path"] || "/"} :#{h["port"]}"
  defp action(%{"tcpSocket" => t}), do: "TCP :#{t["port"]}"
  defp action(%{"grpc" => g}), do: "gRPC :#{g["port"]}"
  defp action(%{"exec" => e}), do: "exec #{Enum.join(e["command"] || [], " ")}"
  defp action(_), do: "—"

  defp probe_failures(events, container, kind) do
    prefix = "#{kind} probe failed"

    events
    |> Enum.filter(
      &(&1.container == container and &1.reason == "Unhealthy" and
          String.starts_with?(&1.message || "", prefix))
    )
    |> Enum.map(& &1.count)
    |> Enum.sum()
  end

  defp state(%{"running" => %{"startedAt" => at}}), do: {:running, at}
  defp state(%{"waiting" => waiting}), do: {:waiting, waiting["reason"] || ""}

  defp state(%{"terminated" => terminated}),
    do: {:terminated, terminated["reason"] || "", terminated["exitCode"]}

  defp state(_), do: {:unknown, nil}

  defp event(e) do
    %{
      type: e["type"],
      reason: e["reason"],
      message: e["message"],
      count: e["count"] || 1,
      container: container_of(get_in(e, ["involvedObject", "fieldPath"])),
      last_seen: e["lastTimestamp"] || e["eventTime"] || e["firstTimestamp"]
    }
  end

  defp container_of("spec.containers{" <> rest), do: String.trim_trailing(rest, "}")
  defp container_of(_), do: nil

  @doc """
  Absolute paths of release binaries in `pod`'s `container`: the executables
  in `bin/` under the release root of each BEAM running there (`-root` on
  its command line, e.g. `/opt/my_app` for a relx release), plus
  #{@release_bin_dir} (a release's name there is a good guess at the binary
  to pick for `connect/6`). Needs `sh` in the container.
  """
  @spec list_binaries(
          String.t() | nil,
          String.t(),
          String.t(),
          String.t(),
          (list(String.t()) -> {binary(), integer()})
        ) ::
          {:ok, [String.t()]} | {:error, term()}
  def list_binaries(kubeconfig, namespace, pod, container, exec \\ &run_kubectl/1) do
    command = ["sh", "-c", @list_binaries_script]

    with {:ok, base} <- cluster_args(kubeconfig, exec) do
      case exec.(exec_args(base, namespace, pod, container, command)) do
        {output, 0} ->
          {:ok, output |> String.split("\n", trim: true) |> Enum.uniq() |> Enum.sort()}

        {output, status} ->
          {:error, {:binary_list_failed, {status, String.trim(output)}}}
      end
    end
  catch
    kind, reason -> {:error, {:binary_list_failed, {kind, reason}}}
  end

  @doc """
  The `kubectl logs` arguments for `pod`'s `container` in `namespace`: the last
  1000 timestamped lines, plus `-f` when `opts[:follow]` or `--previous` when
  `opts[:previous]` (the previous container instance's log).
  """
  @spec logs_args(String.t() | nil, String.t(), String.t(), String.t() | nil, keyword()) ::
          [String.t()]
  def logs_args(kubeconfig, namespace, pod, container, opts) do
    container_args = if container in [nil, ""], do: [], else: ["-c", container]

    mode =
      cond do
        opts[:follow] -> ["-f"]
        opts[:previous] -> ["--previous"]
        true -> []
      end

    kubeconfig_args(kubeconfig) ++
      ["logs", "-n", namespace, pod] ++
      container_args ++ ["--timestamps", "--tail=1000"] ++ mode
  end

  @doc """
  Opens a tunnel to `pod`'s `container` in `namespace` (in the cluster
  `kubeconfig` points at) through `binary` (an absolute path from
  `list_binaries/5`, or a name under #{@release_bin_dir}) and returns the
  node and cookie discovered there,
  with the tunnel to pass to `Target.connect/2` and later to `close/1`.

  `opts[:progress]` is called as `progress.(label, command)` before each
  step, with the kubectl command line it runs (`nil` for steps that run none).

  `opts[:known]` is a `{node, cookie}` read from this pod before (a saved
  connection): it is used as it is, and the pod is not asked again.
  """
  @spec connect(String.t() | nil, String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{node: node(), cookie: atom(), tunnel: %Tunnel{}}} | {:error, term()}
  def connect(kubeconfig, namespace, pod, container, binary, opts \\ []) do
    exec = Keyword.get(opts, :exec, &run_kubectl/1)
    open_forward = Keyword.get(opts, :open_forward, &open_port_forward/4)
    progress = Keyword.get(opts, :progress, fn _label, _command -> :ok end)

    discovery_exec = fn args ->
      progress.("Reading the node name and cookie from the pod", command_line(args))
      exec.(args)
    end

    with {:ok, base} <- cluster_args(kubeconfig, exec),
         {:ok, {node, cookie}} <-
           known_or_discover(opts, base, namespace, pod, container, binary, discovery_exec),
         [short_name, _host] <- String.split(Atom.to_string(node), "@", parts: 2),
         {:ok, epmd_local} <- free_local_port(),
         :ok <-
           step(
             progress,
             "Forwarding the pod's EPMD port",
             port_forward_command(base, namespace, pod, {epmd_local, @epmd_port})
           ),
         {:ok, epmd_forward} <- open_forward.(base, namespace, pod, {epmd_local, @epmd_port}) do
      case open_dist_forward(
             base,
             namespace,
             pod,
             short_name,
             epmd_local,
             progress,
             open_forward
           ) do
        {:ok, {dist_local, dist_forward}} ->
          # refused, like a Docker one, while another live connection has this name
          claim =
            Beamdash.EpmdRoutes.claim(node, {127, 0, 0, 1}, dist_local, :kubectl, fn
              _current, live?, :docker ->
                if live? or node in Node.list(:connected),
                  do: {:error, {:node_name_in_use, node}},
                  else: :ok

              current, live?, _kind ->
                cond do
                  # the node is up: this pod's own connection (or a same-named node)
                  node in Node.list(:connected) and current != nil ->
                    {:error, {:already_connected, node}}

                  live? ->
                    {:error, {:node_name_in_use, node}}

                  true ->
                    :ok
                end
            end)

          case claim do
            :ok ->
              {:ok,
               %{
                 node: node,
                 cookie: cookie,
                 tunnel: %Tunnel{
                   epmd_port: epmd_forward,
                   dist_port: dist_forward,
                   node: node,
                   dist_local: dist_local,
                   epmd_os_pid: port_os_pid(epmd_forward),
                   dist_os_pid: port_os_pid(dist_forward)
                 }
               }}

            {:error, _} = error ->
              close_port_forward(dist_forward)
              close_port_forward(epmd_forward)
              error
          end

        {:error, _} = error ->
          close_port_forward(epmd_forward)
          error
      end
    else
      {:error, _} = error ->
        error

      other ->
        {:error, {:discovery_failed, other}}
    end
  end

  defp known_or_discover(opts, base, namespace, pod, container, binary, discovery_exec) do
    case Keyword.get(opts, :known) do
      nil -> discover(base, namespace, pod, container, binary, discovery_exec)
      known -> {:ok, known}
    end
  end

  defp open_dist_forward(base, namespace, pod, short_name, epmd_local, progress, open_forward) do
    with :ok <- step(progress, "Reading the node's distribution port from EPMD", nil),
         {:ok, dist_port} <-
           Beamdash.EpmdRoutes.dist_port({127, 0, 0, 1}, epmd_local, short_name),
         {:ok, dist_local} <- free_local_port(),
         :ok <-
           step(
             progress,
             "Forwarding the node's distribution port",
             port_forward_command(base, namespace, pod, {dist_local, dist_port})
           ),
         {:ok, dist_forward} <- open_forward.(base, namespace, pod, {dist_local, dist_port}) do
      {:ok, {dist_local, dist_forward}}
    end
  end

  @doc "Closes both port-forwards opened by `connect/6` and forgets the tunnel target."
  @spec close(%Tunnel{} | nil) :: :ok
  def close(nil), do: :ok

  def close(%Tunnel{} = tunnel) do
    close_port_forward(tunnel.epmd_port, tunnel.epmd_os_pid)
    close_port_forward(tunnel.dist_port, tunnel.dist_os_pid)
    node = tunnel.node
    local = tunnel.dist_local
    # A newer tunnel to the same node may have replaced our route by now, so
    # we only forget the route if it is still the one this tunnel made.
    Beamdash.EpmdRoutes.delete(node, {{127, 0, 0, 1}, local})
    :ok
  catch
    _, _ -> :ok
  end

  ## Discovery (kubectl exec ... rpc), no tunnel needed

  defp discover(base, namespace, pod, container, binary, exec) do
    release_bin =
      if Path.type(binary) == :absolute, do: binary, else: Path.join(@release_bin_dir, binary)

    with {:error, elixir_reason} <-
           discover_with(base, namespace, pod, container, release_bin, :elixir, exec),
         {:error, erlang_reason} <-
           discover_with(base, namespace, pod, container, release_bin, :erlang, exec) do
      {:error, {:discovery_failed, {elixir_reason, erlang_reason}}}
    end
  end

  # Mix releases take an expression on `rpc` and print what it writes to
  # stdout. relx releases' `rpc` takes `Mod Fun Args` instead; their `eval`
  # runs an expression on the node and prints its return value as a term
  # (with or without an `{ok, _}` wrapper, depending on the relx version).
  defp discover_with(base, namespace, pod, container, release_bin, flavor, exec) do
    args =
      exec_args(
        base,
        namespace,
        pod,
        container,
        [release_bin | command(flavor)]
      )

    case exec.(args) do
      {output, 0} -> parse_discovery(flavor, output)
      {output, status} -> {:error, {status, String.trim(output)}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp command(:elixir), do: ["rpc", "IO.puts(node()); IO.puts(:erlang.get_cookie())"]
  defp command(:erlang), do: ["eval", "{beamdash_discovery, node(), erlang:get_cookie()}."]

  defp parse_discovery(:erlang, output) do
    with {:ok, tokens, _} <- :erl_scan.string(String.to_charlist(String.trim(output) <> ".")),
         {:ok, term} <- :erl_parse.parse_term(tokens),
         {:beamdash_discovery, node, cookie} when is_atom(node) and is_atom(cookie) <-
           unwrap_ok(term) do
      {:ok, {node, cookie}}
    else
      _ -> {:error, {:unparseable_output, output}}
    end
  end

  defp parse_discovery(:elixir, output) do
    case output |> String.trim() |> String.split("\n") |> Enum.map(&String.trim/1) do
      [node_str, cookie_str] when node_str != "" and cookie_str != "" ->
        {:ok, {String.to_atom(node_str), String.to_atom(cookie_str)}}

      _ ->
        {:error, {:unparseable_output, output}}
    end
  end

  defp unwrap_ok({:ok, term}), do: term
  defp unwrap_ok(term), do: term

  ## kubectl port-forward (kept open until `close/1`)

  defp open_port_forward(base, namespace, pod, {local_port, remote_port}) do
    case System.find_executable("kubectl") do
      nil ->
        {:error, :kubectl_not_found}

      kubectl ->
        port =
          Port.open(
            {:spawn_executable, kubectl},
            [
              :binary,
              :exit_status,
              args: port_forward_args(base, namespace, pod, {local_port, remote_port})
            ]
          )

        case wait_until_forwarding(port) do
          :ok -> {:ok, port}
          {:error, reason} -> {:error, {:port_forward_failed, reason}}
        end
    end
  end

  defp wait_until_forwarding(port, attempts \\ @forward_wait_attempts) do
    receive do
      {^port, {:data, data}} ->
        if String.contains?(data, "Forwarding from") do
          :ok
        else
          wait_until_forwarding(port, attempts)
        end

      {^port, {:exit_status, status}} ->
        {:error, {:kubectl_exited, status}}
    after
      @forward_wait_interval ->
        if attempts > 0 do
          wait_until_forwarding(port, attempts - 1)
        else
          close_port_forward(port)
          {:error, :timeout}
        end
    end
  end

  # The OS pid is kept on the tunnel: once the Target that owns the port has
  # stopped, the port is gone and its pid can no longer be read from it.
  defp close_port_forward(port, os_pid \\ nil) do
    case port_os_pid(port) || recorded_forward_pid(os_pid) do
      nil -> :ok
      pid -> System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true)
    end

    Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  defp port_os_pid(port) when is_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> os_pid
      nil -> nil
    end
  end

  defp port_os_pid(_not_a_port), do: nil

  # The pid recorded for a forward whose port is gone. The process may have
  # exited and its pid been reused, so it is signalled only while it still
  # runs a kubectl port-forward.
  defp recorded_forward_pid(nil), do: nil

  defp recorded_forward_pid(os_pid) do
    case System.cmd("ps", ["-p", Integer.to_string(os_pid), "-o", "command="],
           stderr_to_stdout: true
         ) do
      {command, 0} -> if command =~ "port-forward", do: os_pid
      _ -> nil
    end
  end

  ## Helpers

  # `-c container` only when one is given: a single-container pod needs
  # none, `kubectl exec` already defaults to its one container.
  defp exec_args(base, namespace, pod, container, command) do
    exec = base ++ ["exec", "-n", namespace, pod]
    with_container = if container in [nil, ""], do: exec, else: exec ++ ["-c", container]
    with_container ++ ["--"] ++ command
  end

  @doc "The kubectl command line for `args`, quoted so it can be pasted into a shell."
  def command_line(args), do: Enum.map_join(["kubectl" | args], " ", &shell_quote/1)

  @doc false
  def run_kubectl(args, timeout \\ @kubectl_timeout) do
    case System.find_executable("kubectl") do
      nil ->
        {"kubectl not found on PATH", 127}

      kubectl ->
        port =
          Port.open({:spawn_executable, kubectl}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: Enum.map(args, &String.to_charlist/1)
          ])

        case collect_output(port, System.monotonic_time(:millisecond) + timeout, []) do
          {:ok, output, status} ->
            {output, status}

          :timeout ->
            close_port_forward(port)
            {"kubectl did not answer within #{div(timeout, 1000)} s", 124}
        end
    end
  end

  defp collect_output(port, deadline, acc) do
    receive do
      {^port, {:data, data}} ->
        collect_output(port, deadline, [acc | data])

      {^port, {:exit_status, status}} ->
        {:ok, IO.iodata_to_binary(acc), status}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :timeout
    end
  end

  defp shell_quote(arg) do
    if String.match?(arg, ~r/\A[A-Za-z0-9_.\/:=@+,%-]+\z/),
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\\''") <> "'"
  end

  defp port_forward_args(base, namespace, pod, {local_port, remote_port}) do
    base ++ ["port-forward", "-n", namespace, "pod/#{pod}", "#{local_port}:#{remote_port}"]
  end

  defp port_forward_command(base, namespace, pod, ports),
    do: command_line(port_forward_args(base, namespace, pod, ports))

  defp step(progress, label, command) do
    progress.(label, command)
    :ok
  end

  defp kubeconfig_args(nil), do: []
  defp kubeconfig_args(""), do: []
  defp kubeconfig_args(path), do: ["--kubeconfig", path]

  defp free_local_port do
    with {:ok, socket} <- :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}]),
         {:ok, port} <- :inet.port(socket) do
      :gen_tcp.close(socket)
      {:ok, port}
    else
      {:error, reason} -> {:error, {:port_forward_failed, reason}}
    end
  end
end
