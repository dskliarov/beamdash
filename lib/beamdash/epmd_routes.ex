defmodule Beamdash.EpmdRoutes do
  @moduledoc """
  This module tells `:beamdash_epmd` (`src/beamdash_epmd.erl`) where to
  really find a node whose advertised address we can't connect to as it is.

  Erlang distribution connects to a node by asking the EPMD module for the
  address and port behind `name@host`. Normally that means resolving `host`
  and asking the EPMD daemon there. That doesn't work for:

    * a node in a Kubernetes pod, whose host is a pod IP only the cluster
      can route to: we reach it through a `kubectl port-forward` on
      127.0.0.1 instead (`Beamdash.Kubectl`);
    * a node in a local Docker container, whose host is often `127.0.0.1`
      (the container's own loopback, not ours) or a name that only the
      Docker network's DNS resolves: we reach it at the container's IP
      instead (`Beamdash.Docker`).

  `put/3` records the address and distribution port to use for one node,
  `delete/1` forgets it once the connection it was made for is gone. Routes
  are keyed by the full node name, so nodes that share a short name (three
  replicas of one app, say) each keep their own.

  `put/3` also installs `:beamdash_epmd` as this VM's EPMD module. That only
  takes effect for distribution started afterwards, which is fine: beamdash
  starts distribution itself on the first connect (`Beamdash.Target`).
  """

  @doc """
  Routes `node` to `address` (an IP tuple) and distribution `port`, and makes
  sure `:beamdash_epmd` is the EPMD module that will read it.
  """
  @spec put(node(), :inet.ip_address(), :inet.port_number()) :: :ok
  def put(node, address, port) when is_atom(node) and is_tuple(address) and is_integer(port) do
    install()
    :persistent_term.put(key(node), {address, port})
    :ok
  end

  @doc """
  Routes `node` like `put/3`, but only if `check` accepts the route the node
  has now. `check` gets `current` (the `{address, port}` now routed, or `nil`),
  `live?` (whether the connect that made that route is still running) and
  `owner_kind` (the `kind` that made it, or `nil`). It returns `:ok` or
  `{:error, reason}`. The check and the write run under a lock, so two
  connections to nodes with one name can't both pass. `kind` (`:docker` or
  `:kubectl`) is recorded with the route.
  """
  @spec claim(
          node(),
          :inet.ip_address(),
          :inet.port_number(),
          atom(),
          (term(), boolean(), atom() | nil -> :ok | {:error, term()})
        ) :: :ok | {:error, term()}
  def claim(node, address, port, kind, check) when is_atom(node) do
    :global.trans(
      {{__MODULE__, node}, self()},
      fn ->
        case check.(get(node), owner_alive?(node), kind_of(node)) do
          :ok ->
            :ok = put(node, address, port)
            :persistent_term.put(owner_key(node), self())
            :persistent_term.put(kind_key(node), kind)
            :ok

          {:error, _} = error ->
            error
        end
      end,
      [node()]
    )
  end

  defp kind_of(node), do: :persistent_term.get(kind_key(node), nil)

  defp kind_key(node), do: {__MODULE__, :kind, node}

  # The process that made the route, while it is in use: a connect task that
  # was killed before it connected leaves its route, and that must not block
  # the node's name for good.
  defp owner_alive?(node) do
    case :persistent_term.get(owner_key(node), nil) do
      pid when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end

  defp owner_key(node), do: {__MODULE__, :owner, node}

  @doc "Forgets the route for `node`. `nil` (no route was made) is ignored."
  @spec delete(node() | nil) :: :ok
  def delete(nil), do: :ok

  def delete(node) when is_atom(node) do
    :persistent_term.erase(key(node))
    :persistent_term.erase(owner_key(node))
    :persistent_term.erase(kind_key(node))
    :ok
  end

  @doc """
  Forgets the route for `node`, but only while it is still `route` (an
  `{address, port}` as `put/3` stored it). A connection that ends calls
  this with its own route, so it never erases the route of a newer
  connection to the same node that was made in the meantime.
  """
  @spec delete(node() | nil, {:inet.ip_address(), :inet.port_number()}) :: :ok
  def delete(nil, _route), do: :ok

  def delete(node, route) when is_atom(node) do
    if get(node) == route do
      :persistent_term.erase(key(node))
      :persistent_term.erase(owner_key(node))
      :persistent_term.erase(kind_key(node))
    end

    :ok
  end

  @doc "The `{address, port}` `node` is routed to, or `nil`."
  @spec get(node()) :: {:inet.ip_address(), :inet.port_number()} | nil
  def get(node) when is_atom(node), do: :persistent_term.get(key(node), nil)

  @doc """
  Asks the EPMD daemon at `address`:`epmd_port` which distribution port the
  node called `short_name` (the part before `@`) listens on.

  This is a minimal EPMD client: a NAMES_REQ is a 2-byte length and the `n`
  opcode, and the reply is EPMD's own 4-byte port followed by one
  `name <name> at port <port>` line per registered node. We use NAMES_REQ
  rather than PORT_PLEASE2 because it is the same request `epmd -names`
  makes, so whatever that prints when someone debugs by hand is exactly
  what we parse here.
  """
  @spec dist_port(:inet.ip_address(), :inet.port_number(), String.t()) ::
          {:ok, :inet.port_number()} | {:error, term()}
  def dist_port(address, epmd_port, short_name) do
    with {:ok, sock} <-
           :gen_tcp.connect(address, epmd_port, [:binary, active: false, packet: 0], 5_000),
         {:ok, resp} <- request_names(sock) do
      parse_names(resp, short_name)
    else
      {:error, reason} -> {:error, {:epmd_discovery_failed, reason}}
    end
  end

  # Sends the request and reads the reply; the socket is closed either way.
  defp request_names(sock) do
    case :gen_tcp.send(sock, <<1::16, ?n>>) do
      :ok ->
        recv_all(sock, <<>>)

      {:error, reason} ->
        :gen_tcp.close(sock)
        {:error, reason}
    end
  end

  # EPMD closes the socket once it has written every name, so read until
  # then: a host running many nodes can need more than one packet. A
  # forwarded socket (kubectl port-forward) may not pass the close on
  # promptly, so a pause after some data also counts as the end.
  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, if(acc == <<>>, do: 5_000, else: 500)) do
      {:ok, data} ->
        recv_all(sock, acc <> data)

      {:error, reason} when reason in [:closed, :timeout] and acc != <<>> ->
        :gen_tcp.close(sock)
        {:ok, acc}

      {:error, reason} ->
        :gen_tcp.close(sock)
        {:error, reason}
    end
  end

  @doc false
  def parse_names(<<_epmd_port::32, rest::binary>>, short_name) do
    ports =
      rest
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case Regex.run(~r/^name (\S+) at port (\d+)/, line) do
          [_, ^short_name, port_str] -> [String.to_integer(port_str)]
          _ -> []
        end
      end)

    case ports do
      [port | _] -> {:ok, port}
      [] -> {:error, {:epmd_discovery_failed, {:not_found, short_name}}}
    end
  end

  def parse_names(other, _short_name),
    do: {:error, {:epmd_discovery_failed, {:bad_reply, other}}}

  # Distribution only calls an EPMD module's address_please/3 when
  # `function_exported?/3` says it has one, and that is false for a module
  # that isn't loaded yet. When distribution starts after this, starting the
  # module's EPMD worker loads it; but when distribution is already running
  # (a direct connection came first), nothing would, and every lookup would
  # quietly fall back to resolving the node's host. So load it here.
  defp install do
    Code.ensure_loaded!(:beamdash_epmd)

    case Application.get_env(:kernel, :epmd_module) do
      :beamdash_epmd -> :ok
      _ -> Application.put_env(:kernel, :epmd_module, :beamdash_epmd)
    end
  end

  # The same key `:beamdash_epmd.address_please/3` builds from the name and
  # host it is asked about, both as charlists.
  defp key(node) do
    [name, host] = node |> Atom.to_string() |> String.split("@", parts: 2)
    {:beamdash_epmd, :route, String.to_charlist(name), String.to_charlist(host)}
  end
end
