defmodule Beamdash.Docker do
  @moduledoc """
  This module finds Erlang and Elixir nodes running in local Docker
  containers and gets `Beamdash.Target` connected to them, so a stack started
  with `docker compose up` (an app plus a few of its dependencies, say) can be
  inspected without typing node names and cookies or publishing ports.

  ## Finding the nodes

  `list_nodes/1` runs `docker ps` and then `docker top <container>` for each
  running container, and keeps the ones with a `beam.smp` process started
  with `-name` or `-sname`. `docker top` runs `ps` on the Docker host rather
  than inside the container, so this also works for images with no shell
  (distroless, scratch), and it costs no `docker exec` per container. The
  BEAM's command line carries everything we need: the node name, usually the
  cookie (`-setcookie`, which both Mix and relx release scripts pass), and
  `-home`, where an `.erlang.cookie` file would be.

  ## Connecting

  The node name a container's node advertises is rarely one we can use from
  the host. Typical ones are `app@127.0.0.1`, which is the container's own
  loopback, and `app@app-1.app.local`, a name only Docker's embedded DNS
  resolves. So `connect/2` doesn't try that host. It reads the container's IP
  with `docker inspect`, asks the EPMD running in the container (at that IP,
  port 4369) for the node's distribution port, and routes the node there
  with `Beamdash.EpmdRoutes`. `Beamdash.Target` then connects to the node by
  its real name, and `:beamdash_epmd` hands distribution the container's
  address instead of the advertised one.

  Unlike Kubernetes (`Beamdash.Kubectl`) there's no tunnel to open or keep
  alive: on Linux, the bridge networks Docker creates are ordinary network
  interfaces on the host, so the host can reach every container's IP and
  every port the container listens on, published or not. A container on the
  host network (`network_mode: host`) has no IP of its own and is reached at
  127.0.0.1.

  ## Why this doesn't work on macOS (yet)

  Docker Desktop on macOS doesn't run containers on the Mac itself. It runs
  them in a small Linux VM, and the bridge networks and container IPs
  (172.17.0.0/16 and friends) only exist inside that VM. The macOS host has
  no route to them, so the EPMD lookup in `connect/2` times out (or is
  refused) and no connection is made; only ports published with `-p` are
  forwarded from the Mac to the VM. Listing nodes still works there, since
  `docker ps`, `docker top` and `docker inspect` all go through the Docker
  API rather than the network.

  Some other macOS runtimes do route container IPs to the host (OrbStack
  does by default), and with those connecting works the same as on Linux.
  Supporting Docker Desktop would mean opening a tunnel the way the
  Kubernetes connection does, for example a throwaway
  `docker run --network container:<target> alpine/socat` forwarding both
  EPMD and the distribution port to published ports on the Mac. On Linux,
  including Docker running inside WSL2, none of that is needed.
  """

  alias Beamdash.EpmdRoutes

  @epmd_port 4369
  @docker_timeout 30_000
  # A listing runs `docker top` and then `docker inspect` per container, each
  # with @docker_timeout, so the whole listing waits longer than that. Shorter
  # would kill the task first and leave its docker process running.
  @list_timeout 90_000
  @max_node_name 255

  defmodule Route do
    @moduledoc false
    # What `Beamdash.Target` holds on to for a Docker connection, the way it
    # holds a `Beamdash.Kubectl.Tunnel` for a kubectl one: the node whose
    # route `Beamdash.Docker.close/1` removes, and the `{address, port}` it
    # was routed to, so that only that route is removed.
    defstruct [:node, :address, :port]
  end

  @typedoc "A container with a distributed BEAM in it, as `list_nodes/1` lists it."
  @type listed :: %{container: String.t(), image: String.t(), node: node()}

  @doc """
  The running containers that have a distributed Erlang or Elixir node in
  them, sorted by container name. A BEAM started without `-name` or `-sname`
  can't be connected to, so its container isn't listed.
  """
  @spec list_nodes((list(String.t()) -> {binary(), integer()})) ::
          {:ok, [listed()]} | {:error, term()}
  def list_nodes(exec \\ &run_docker/1) do
    case exec.(["ps", "--format", "{{.Names}}\t{{.Image}}"]) do
      {output, 0} ->
        containers =
          for line <- String.split(output, "\n", trim: true),
              [name, image] <- [String.split(line, "\t", parts: 2)],
              do: {name, image}

        nodes =
          containers
          |> Task.async_stream(fn {name, image} -> listed(name, image, exec) end,
            timeout: @list_timeout,
            on_timeout: :kill_task
          )
          |> Enum.flat_map(fn
            {:ok, %{} = listed} -> [listed]
            _ -> []
          end)
          |> Enum.sort_by(& &1.container)

        {:ok, nodes}

      {output, status} ->
        {:error, {:docker_failed, {status, String.trim(output)}}}
    end
  catch
    kind, reason -> {:error, {:docker_failed, {kind, reason}}}
  end

  # A container we can't `docker top` (it stopped meanwhile, say) is just left out.
  defp listed(container, image, exec) do
    with {:ok, flags} <- beam_flags(container, exec),
         {:ok, node} <- node_name(flags, fn -> hostname(container, exec) end) do
      %{container: container, image: image, node: node}
    else
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  @doc """
  The container running `node`, found among the containers running now
  (`list_nodes/1`). Used when switching to a peer node
  (`Beamdash.Target.switch/2`), which has no container of its own yet.
  """
  @spec find_container(node(), (list(String.t()) -> {binary(), integer()})) ::
          {:ok, String.t()} | {:error, term()}
  def find_container(node, exec \\ &run_docker/1) do
    with {:ok, nodes} <- list_nodes(exec) do
      case Enum.find(nodes, &(&1.node == node)) do
        %{container: container} -> {:ok, container}
        nil -> {:error, {:container_not_found, node}}
      end
    end
  end

  @doc "The image `container` runs, as `docker inspect` reports it."
  @spec image(String.t(), (list(String.t()) -> {binary(), integer()})) ::
          {:ok, String.t()} | {:error, term()}
  def image(container, exec \\ &run_docker/1) do
    with {:ok, info} <- inspect_container(container, exec) do
      {:ok, get_in(info, ["Config", "Image"]) || ""}
    end
  end

  @doc """
  The application an image is, for telling apart connections to different
  apps: its repository without the registry, tag or digest, the same way
  `Beamdash.Kubectl.image_repository/1` does for a pod's image.
  """
  def image_repository(image), do: Beamdash.Kubectl.image_repository(image)

  @doc """
  Finds the node in `container`, its cookie and where to reach it, and
  routes the node there (see the moduledoc). Returns the node and cookie to
  connect with, and the `%Route{}` to pass to `close/1` once the connection
  is over.

  `opts[:progress]` is called as `progress.(label, command)` before each
  step, with the docker command line it runs (`nil` for steps that run none),
  so the connection bar can show what a slow connect is waiting on.
  """
  @spec connect(String.t(), keyword()) ::
          {:ok, %{node: node(), cookie: atom() | nil, route: %Route{}}} | {:error, term()}
  def connect(container, opts \\ []) do
    exec = Keyword.get(opts, :exec, &run_docker/1)
    progress = Keyword.get(opts, :progress, fn _label, _command -> :ok end)
    epmd_port = Keyword.get(opts, :epmd_port, @epmd_port)

    reported = fn label ->
      fn args ->
        progress.(label, command_line(args))
        exec.(args)
      end
    end

    with {:ok, flags} <-
           beam_flags(container, reported.("Reading the node name from the container")),
         {:ok, info} <-
           inspect_container(container, reported.("Reading the container's address")),
         {:ok, node} <- node_name(flags, fn -> {:ok, info_hostname(info)} end),
         {:ok, address} <- address(info),
         [short_name, _host] = String.split(Atom.to_string(node), "@", parts: 2),
         :ok <- step(progress, "Reading the node's distribution port from EPMD"),
         {:ok, port} <- reach(container, address, epmd_port, short_name) do
      cookie = cookie(flags, info, container, reported.("Reading the cookie from the container"))

      # Checked before the route is written: a route to a node that is already
      # connected would redirect that node's own address too (see EpmdRoutes).
      :ok = reserve(node, address, port)

      {:ok,
       %{node: node, cookie: cookie, route: %Route{node: node, address: address, port: port}}}
    end
  catch
    {:refused, reason} -> {:error, reason}
    kind, reason -> {:error, {:docker_failed, {kind, reason}}}
  end

  # Writes the route for `node` only if no other connection uses its name:
  # a route to another container or pod, or a node connected some other way,
  # means a different node that happens to share the name. The same container
  # again is `:already_connected`, so the existing connection is selected.
  defp reserve(node, address, port) do
    result =
      EpmdRoutes.claim(node, address, port, :docker, fn current, live?, owner_kind ->
        connected? = node in Node.list(:connected)
        mine? = current == {address, port}

        cond do
          # a node of this name is up: the same container (or one with no
          # route, connected some other way) is the existing connection
          connected? and owner_kind == :kubectl -> {:error, {:node_name_in_use, node}}
          connected? and current in [nil, {address, port}] -> {:error, {:already_connected, node}}
          connected? -> {:error, {:node_name_in_use, node}}
          # the same container is already being connected by another connect
          mine? and live? -> {:error, {:already_connecting, node}}
          current in [nil, {address, port}] -> :ok
          # a route another connect is still making: the name is taken
          live? -> {:error, {:node_name_in_use, node}}
          # a route left by a connect that died before it connected
          true -> :ok
        end
      end)

    case result do
      :ok -> :ok
      {:error, reason} -> throw({:refused, reason})
    end
  end

  defp step(progress, label) do
    progress.(label, nil)
    :ok
  end

  @doc """
  Forgets the route `connect/2` made, unless a newer one replaced it. Safe to
  call more than once.
  """
  @spec close(%Route{} | nil) :: :ok
  def close(nil), do: :ok

  def close(%Route{node: node, address: address, port: port}),
    do: EpmdRoutes.delete(node, {address, port})

  # The EPMD lookup is the first time we touch the container over the
  # network, so a failure here is where an unroutable container IP shows up
  # (Docker Desktop on macOS, see the moduledoc): say so instead of passing
  # on a bare :timeout.
  defp reach(container, address, epmd_port, short_name) do
    case EpmdRoutes.dist_port(address, epmd_port, short_name) do
      {:ok, port} ->
        {:ok, port}

      {:error, {:epmd_discovery_failed, reason}}
      when reason in [:timeout, :econnrefused, :ehostunreach, :enetunreach] ->
        {:error, {:docker_unreachable, container, :inet.ntoa(address) |> to_string(), reason}}

      {:error, _} = error ->
        error
    end
  end

  ## The BEAM's command line, through `docker top`

  @doc false
  # The flags of the first `beam.smp` in `container` that we care about, as a
  # map with string keys: "name", "sname", "setcookie" and "home".
  def beam_flags(container, exec) do
    # docker top refuses a `ps` format without a PID column, so the pid
    # comes along and is dropped from each line.
    case exec.(["top", container, "-eo", "pid,args"]) do
      {output, 0} ->
        commands =
          for line <- String.split(output, "\n", trim: true),
              [_pid, command] <- [String.split(String.trim(line), ~r/\s+/, parts: 2)],
              do: command

        case Enum.find(commands, &beam_line?/1) do
          nil -> {:error, {:no_beam, container}}
          command -> {:ok, parse_flags(command)}
        end

      {output, status} ->
        {:error, {:docker_failed, {status, String.trim(output)}}}
    end
  end

  # `beam.smp` is the emulator a release or `erl` ends up exec'ing; the
  # `erl`/`iex` shell scripts that start it don't stay around as their own
  # process, so they don't need to be matched.
  defp beam_line?(line) do
    line |> String.split(" ", parts: 2) |> hd() |> Path.basename() == "beam.smp"
  end

  @flags ~w(name sname setcookie home)

  @doc false
  def parse_flags(line) do
    line
    |> String.split()
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(%{}, fn
      ["-" <> flag, value], acc when flag in @flags -> Map.put_new(acc, flag, value)
      _, acc -> acc
    end)
  end

  @doc false
  # The node name the BEAM registered with, from `-name` or `-sname`. Without
  # an `@`, Erlang appends this machine's (here: the container's) hostname:
  # in full for `-name` and up to the first dot for `-sname`, so that's what
  # `hostname` is called for.
  def node_name(%{"name" => name}, hostname), do: full_name(name, hostname, & &1)

  def node_name(%{"sname" => name}, hostname),
    do: full_name(name, hostname, &(&1 |> String.split(".") |> hd()))

  def node_name(_flags, _hostname), do: {:error, :beam_not_distributed}

  defp full_name(name, hostname, trim) do
    if String.contains?(name, "@") do
      to_node(name)
    else
      with {:ok, host} when host != "" <- hostname.(),
           do: to_node("#{name}@#{trim.(host)}"),
           else: (_ -> {:error, :beam_not_distributed})
    end
  end

  # Container output becomes atoms here, and atoms are limited to 255
  # characters, so a name that is too long or malformed is refused instead.
  defp to_node(name) do
    if String.length(name) <= @max_node_name and
         String.match?(name, ~r/\A[^@\s]+@[^@\s]+\z/),
       do: {:ok, String.to_atom(name)},
       else: {:error, :beam_not_distributed}
  end

  defp to_cookie(cookie) when is_binary(cookie) do
    if cookie != "" and String.length(cookie) <= @max_node_name and
         not String.match?(cookie, ~r/\s/),
       do: String.to_atom(cookie),
       else: nil
  end

  defp to_cookie(_), do: nil

  defp hostname(container, exec) do
    with {:ok, info} <- inspect_container(container, exec), do: {:ok, info_hostname(info)}
  end

  # A container's hostname is Config.Hostname, plus Config.Domainname when
  # compose sets one (`domainname:`).
  defp info_hostname(info) do
    case {get_in(info, ["Config", "Hostname"]), get_in(info, ["Config", "Domainname"])} do
      {host, domain} when domain in [nil, ""] -> host || ""
      {host, domain} -> "#{host}.#{domain}"
    end
  end

  ## Cookie

  # In the order they'd most likely be set: on the command line (what
  # release scripts do), then the `RELEASE_COOKIE` environment variable a Mix
  # release reads, then the `.erlang.cookie` file in the node's home. When
  # none of those has it, connect without one: the node may share this VM's
  # own default cookie.
  defp cookie(%{"setcookie" => cookie}, _info, _container, _exec), do: to_cookie(cookie)

  defp cookie(flags, info, container, exec) do
    env = get_in(info, ["Config", "Env"]) || []

    case Enum.find_value(env, &env_value(&1, "RELEASE_COOKIE")) do
      cookie when cookie not in [nil, ""] -> to_cookie(cookie)
      _ -> cookie_file(flags, env, container, exec)
    end
  end

  defp cookie_file(flags, env, container, exec) do
    home = flags["home"] || Enum.find_value(env, &env_value(&1, "HOME")) || "/root"

    case exec.(["exec", container, "cat", Path.join(home, ".erlang.cookie")]) do
      {output, 0} ->
        # warnings may precede the cookie on the merged output: it is the last line
        output |> String.split("\n", trim: true) |> List.last("") |> String.trim() |> to_cookie()

      _ ->
        nil
    end
  end

  defp env_value(entry, key) do
    case String.split(entry, "=", parts: 2) do
      [^key, value] -> value
      _ -> nil
    end
  end

  ## Address

  @doc false
  # The container's IP on the first network that gave it one, or 127.0.0.1
  # when it shares the host's network and so has no IP of its own.
  def address(info) do
    networks = get_in(info, ["NetworkSettings", "Networks"]) || %{}
    mode = get_in(info, ["HostConfig", "NetworkMode"])

    ip =
      networks
      |> Enum.sort_by(fn {name, _} -> name end)
      |> Enum.find_value(fn {_name, net} ->
        if net["IPAddress"] not in [nil, ""], do: net["IPAddress"]
      end)

    cond do
      ip ->
        case :inet.parse_address(String.to_charlist(ip)) do
          {:ok, address} -> {:ok, address}
          {:error, _} -> {:error, {:bad_container_address, ip}}
        end

      mode == "host" ->
        {:ok, {127, 0, 0, 1}}

      true ->
        {:error, {:no_container_address, get_in(info, ["Name"])}}
    end
  end

  defp inspect_container(container, exec) do
    case exec.(["inspect", "--type", "container", container]) do
      {output, 0} ->
        case Jason.decode(json_payload(output)) do
          {:ok, [info | _]} -> {:ok, info}
          _ -> {:error, {:docker_failed, {:unparseable_inspect, container}}}
        end

      {output, status} ->
        {:error, {:docker_failed, {status, String.trim(output)}}}
    end
  end

  ## Running docker

  @doc "The docker command line for `args`, quoted so it can be pasted into a shell."
  def command_line(args), do: Enum.map_join(["docker" | args], " ", &shell_quote/1)

  @doc false
  # docker prints its warnings (stderr, merged into the output) before the
  # JSON; the JSON is everything from the first line that starts with "[".
  defp json_payload(output) do
    case Regex.run(~r/^\[.*/ms, output) do
      [json] -> json
      nil -> output
    end
  end

  def run_docker(args, timeout \\ @docker_timeout) do
    case System.find_executable("docker") do
      nil ->
        {"docker not found on PATH", 127}

      docker ->
        port =
          Port.open({:spawn_executable, docker}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: Enum.map(args, &String.to_charlist/1)
          ])

        case collect_output(port, System.monotonic_time(:millisecond) + timeout, []) do
          {:ok, output, status} ->
            {output, status}

          :timeout ->
            kill(port)
            {"docker did not answer within #{div(timeout, 1000)} s", 124}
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

  # `Port.close/1` alone leaves the docker CLI running, as it does kubectl.
  defp kill(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> System.cmd("kill", [Integer.to_string(os_pid)], stderr_to_stdout: true)
      nil -> :ok
    end

    Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  defp shell_quote(arg) do
    if String.match?(arg, ~r/\A[A-Za-z0-9_.\/:=@+,%-]+\z/),
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\\''") <> "'"
  end
end
