defmodule Beamdash.DockerTest do
  # Not async: connect/2 writes routes into persistent_term, which the
  # EpmdRoutes tests also read.
  use ExUnit.Case, async: false

  alias Beamdash.{Docker, EpmdRoutes}
  alias Beamdash.Test.Fixture

  @release_beam "/app/erts-17.1.1/bin/beam.smp -fnu -- -root /app -bindir /app/erts-17.1.1/bin " <>
                  "-progname erl -- -home /app -- -noshell -s elixir start_cli -mode embedded " <>
                  "-setcookie local-cookie -name pace_keeper@pace-keeper-1.pace-keeper.local " <>
                  "-config /app/releases/0.1.0/sys"

  test "a warning before docker's JSON does not break reading the image" do
    exec = fn ["inspect" | _] ->
      {"WARNING: Error parsing config file: bad json\n" <>
         ~s([{"Config": {"Image": "pace-keeper:1.2"}}]\n), 0}
    end

    assert {:ok, "pace-keeper:1.2"} = Docker.image("pace-keeper-1", exec)
  end

  test "a node name too long for an atom is refused rather than crashing the listing" do
    long = String.duplicate("a", 300)
    flags = %{"name" => "#{long}@host"}
    assert {:error, :beam_not_distributed} = Docker.node_name(flags, fn -> {:ok, "h"} end)
  end

  defp top(lines) do
    rows = Enum.with_index(lines, 100) |> Enum.map(fn {line, pid} -> "#{pid}    #{line}" end)
    {Enum.join(["PID                 COMMAND" | rows], "\n") <> "\n", 0}
  end

  defp inspect_json(overrides \\ %{}) do
    info =
      Map.merge(
        %{
          "Name" => "/pace-keeper-1",
          "Config" => %{
            "Hostname" => "pace-keeper-1",
            "Domainname" => "",
            "Image" => "pace-keeper:latest",
            "Env" => ["PATH=/usr/bin", "HOME=/app"]
          },
          "HostConfig" => %{"NetworkMode" => "rtb-gateway-network"},
          "NetworkSettings" => %{
            "Networks" => %{"rtb-gateway-network" => %{"IPAddress" => "127.0.0.1"}}
          }
        },
        overrides,
        fn _key, a, b -> if is_map(a) and is_map(b), do: Map.merge(a, b), else: b end
      )

    {Jason.encode!([info]), 0}
  end

  # A one-shot EPMD that answers NAMES_REQ with `names`, on a free local port.
  defp fake_epmd(names) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listen)
      {:ok, <<1::16, ?n>>} = :gen_tcp.recv(sock, 3)
      body = Enum.map_join(names, fn {name, p} -> "name #{name} at port #{p}\n" end)
      :ok = :gen_tcp.send(sock, <<4369::32, body::binary>>)
      :gen_tcp.close(sock)
      :gen_tcp.close(listen)
    end)

    port
  end

  describe "parse_flags/1" do
    test "reads the node name, cookie and home off a release's beam.smp command line" do
      assert Docker.parse_flags(@release_beam) == %{
               "name" => "pace_keeper@pace-keeper-1.pace-keeper.local",
               "setcookie" => "local-cookie",
               "home" => "/app"
             }
    end

    test "reads -sname, and keeps the first of a flag given twice" do
      assert Docker.parse_flags("beam.smp -- -sname foo -sname bar") == %{"sname" => "foo"}
    end
  end

  describe "node_name/2" do
    test "-name with a host is used as it is" do
      assert {:ok, :"api@127.0.0.1"} =
               Docker.node_name(%{"name" => "api@127.0.0.1"}, fn -> flunk("not needed") end)
    end

    test "-name without a host gets the container's full hostname" do
      assert {:ok, :"api@api-1.local"} =
               Docker.node_name(%{"name" => "api"}, fn -> {:ok, "api-1.local"} end)
    end

    test "-sname without a host gets the hostname up to the first dot" do
      assert {:ok, :"api@api-1"} =
               Docker.node_name(%{"sname" => "api"}, fn -> {:ok, "api-1.local"} end)
    end

    test "a BEAM without -name or -sname is not distributed" do
      assert {:error, :beam_not_distributed} = Docker.node_name(%{}, fn -> {:ok, "x"} end)
    end
  end

  describe "address/1" do
    test "is the container's IP on its network" do
      {json, 0} =
        inspect_json(%{
          "NetworkSettings" => %{"Networks" => %{"n" => %{"IPAddress" => "172.22.0.16"}}}
        })

      [info] = Jason.decode!(json)
      assert {:ok, {172, 22, 0, 16}} = Docker.address(info)
    end

    test "is 127.0.0.1 for a container on the host network" do
      info = %{
        "HostConfig" => %{"NetworkMode" => "host"},
        "NetworkSettings" => %{"Networks" => %{"host" => %{"IPAddress" => ""}}}
      }

      assert {:ok, {127, 0, 0, 1}} = Docker.address(info)
    end

    test "is an error for a container with no IP" do
      info = %{"Name" => "/lonely", "NetworkSettings" => %{"Networks" => %{}}}
      assert {:error, {:no_container_address, "/lonely"}} = Docker.address(info)
    end
  end

  describe "list_nodes/1" do
    test "lists only containers running a distributed BEAM, sorted by name" do
      exec = fn
        ["ps" | _] ->
          {"rtb-gateway\trtb-gateway:local\npostgres\tpostgres:15\npace-keeper-1\tpace-keeper:latest\nworker\tworker:1\n",
           0}

        ["top", "rtb-gateway" | _] ->
          top([
            "/app/erts/bin/beam.smp -- -root /app -name rtb-gateway@127.0.0.1",
            "epmd -daemon"
          ])

        ["top", "pace-keeper-1" | _] ->
          top([@release_beam])

        ["top", "postgres" | _] ->
          top(["postgres: checkpointer"])

        # a BEAM without distribution can't be connected to
        ["top", "worker" | _] ->
          top(["/usr/lib/erlang/erts/bin/beam.smp -- -root /usr/lib/erlang -noshell"])
      end

      assert {:ok,
              [
                %{
                  container: "pace-keeper-1",
                  image: "pace-keeper:latest",
                  node: :"pace_keeper@pace-keeper-1.pace-keeper.local"
                },
                %{
                  container: "rtb-gateway",
                  image: "rtb-gateway:local",
                  node: :"rtb-gateway@127.0.0.1"
                }
              ]} = Docker.list_nodes(exec)
    end

    test "reports docker failing" do
      exec = fn ["ps" | _] -> {"Cannot connect to the Docker daemon", 1} end

      assert {:error, {:docker_failed, {1, "Cannot connect to the Docker daemon"}}} =
               Docker.list_nodes(exec)
    end
  end

  describe "connect/2" do
    test "routes the node to the container's address and the port its EPMD gives" do
      node = :"pace_keeper@pace-keeper-1.pace-keeper.local"
      on_exit(fn -> EpmdRoutes.delete(node) end)
      epmd = fake_epmd([{"other", 1111}, {"pace_keeper", 45_695}])

      exec = fn
        ["top", "pace-keeper-1" | _] -> top([@release_beam])
        ["inspect", "--type", "container", "pace-keeper-1"] -> inspect_json()
      end

      parent = self()
      progress = fn label, command -> send(parent, {:step, label, command}) end

      assert {:ok, %{node: ^node, cookie: :"local-cookie", route: route}} =
               Docker.connect("pace-keeper-1", exec: exec, epmd_port: epmd, progress: progress)

      assert %Docker.Route{node: ^node, address: {127, 0, 0, 1}, port: 45_695} = route

      assert EpmdRoutes.get(node) == {{127, 0, 0, 1}, 45_695}
      assert_received {:step, "Reading the node name from the container", "docker top " <> _}

      # :beamdash_epmd hands distribution that address for this node only
      assert {:ok, {127, 0, 0, 1}, 45_695, 6} =
               :beamdash_epmd.address_please(
                 ~c"pace_keeper",
                 ~c"pace-keeper-1.pace-keeper.local",
                 :inet
               )

      :ok = Docker.close(route)
      assert EpmdRoutes.get(node) == nil
    end

    test "refuses a node that is already connected, without touching its route" do
      {peer, node} = Fixture.start_peer()
      on_exit(fn -> Fixture.stop_peer(peer) end)
      true = Node.set_cookie(node, String.to_atom(Fixture.cookie()))
      true = Node.connect(node)
      [short, _host] = node |> Atom.to_string() |> String.split("@", parts: 2)
      epmd = fake_epmd([{short, 45_700}])
      beam = "/app/erts/bin/beam.smp -- -setcookie local-cookie -name #{node}"

      exec = fn
        ["top", "pace-keeper-1" | _] -> top([beam])
        ["inspect", "--type", "container", "pace-keeper-1"] -> inspect_json()
      end

      # the existing connection's route (this same container), which a refused
      # connect must not touch
      :ok = EpmdRoutes.put(node, {127, 0, 0, 1}, 45_700)
      on_exit(fn -> EpmdRoutes.delete(node) end)

      assert {:error, {:already_connected, ^node}} =
               Docker.connect("pace-keeper-1", exec: exec, epmd_port: epmd)

      assert EpmdRoutes.get(node) == {{127, 0, 0, 1}, 45_700}
    end

    test "a node connected some other way, with no route, is the existing connection" do
      {peer, node} = Fixture.start_peer()
      on_exit(fn -> Fixture.stop_peer(peer) end)
      true = Node.set_cookie(node, String.to_atom(Fixture.cookie()))
      true = Node.connect(node)
      [short, _host] = node |> Atom.to_string() |> String.split("@", parts: 2)
      epmd = fake_epmd([{short, 45_700}])
      beam = "/app/erts/bin/beam.smp -- -setcookie local-cookie -name #{node}"

      exec = fn
        ["top", "pace-keeper-1" | _] -> top([beam])
        ["inspect", "--type", "container", "pace-keeper-1"] -> inspect_json()
      end

      assert EpmdRoutes.get(node) == nil

      assert {:error, {:already_connected, ^node}} =
               Docker.connect("pace-keeper-1", exec: exec, epmd_port: epmd)

      assert EpmdRoutes.get(node) == nil
    end

    test "refuses a container whose node name another connection uses, keeping its route" do
      node = :"pace_keeper@pace-keeper-1.pace-keeper.local"
      on_exit(fn -> EpmdRoutes.delete(node) end)
      epmd = fake_epmd([{"pace_keeper", 45_695}])

      exec = fn
        ["top", "pace-keeper-1" | _] -> top([@release_beam])
        ["inspect", "--type", "container", "pace-keeper-1"] -> inspect_json()
      end

      # another container (or pod) already routed under this name, from a live
      # connect (this test process stands in for it)
      :ok = EpmdRoutes.claim(node, {10, 9, 9, 9}, 45_696, :docker, fn _, _, _ -> :ok end)

      assert {:error, {:node_name_in_use, ^node}} =
               Docker.connect("pace-keeper-1", exec: exec, epmd_port: epmd)

      assert EpmdRoutes.get(node) == {{10, 9, 9, 9}, 45_696}
    end

    test "a second connect to a container that is still being connected is refused" do
      node = :"pace_keeper@pace-keeper-1.pace-keeper.local"
      on_exit(fn -> EpmdRoutes.delete(node) end)
      epmd = fake_epmd([{"pace_keeper", 45_695}])

      exec = fn
        ["top", "pace-keeper-1" | _] -> top([@release_beam])
        ["inspect", "--type", "container", "pace-keeper-1"] -> inspect_json()
      end

      # the first connect of this container, still running (this process stands in for it)
      :ok = EpmdRoutes.claim(node, {127, 0, 0, 1}, 45_695, :docker, fn _, _, _ -> :ok end)

      assert {:error, {:already_connecting, ^node}} =
               Docker.connect("pace-keeper-1", exec: exec, epmd_port: epmd)
    end

    test "a route left by a connect that died does not block the node name" do
      node = :"pace_keeper@pace-keeper-1.pace-keeper.local"
      on_exit(fn -> EpmdRoutes.delete(node) end)
      epmd = fake_epmd([{"pace_keeper", 45_695}])

      exec = fn
        ["top", "pace-keeper-1" | _] -> top([@release_beam])
        ["inspect", "--type", "container", "pace-keeper-1"] -> inspect_json()
      end

      # a connect that claimed the name and was killed before it connected
      owner =
        spawn(fn ->
          :ok = EpmdRoutes.claim(node, {10, 9, 9, 9}, 45_696, :docker, fn _, _, _ -> :ok end)
        end)

      ref = Process.monitor(owner)
      assert_receive {:DOWN, ^ref, _, _, _}

      assert {:ok, %{node: ^node, route: %Docker.Route{address: {127, 0, 0, 1}}}} =
               Docker.connect("pace-keeper-1", exec: exec, epmd_port: epmd)
    end

    test "closing a connection leaves a newer route to the same node alone" do
      node = :"pace_keeper@pace-keeper-1.pace-keeper.local"
      on_exit(fn -> EpmdRoutes.delete(node) end)
      epmd = fake_epmd([{"pace_keeper", 45_695}])

      exec = fn
        ["top", "pace-keeper-1" | _] -> top([@release_beam])
        ["inspect", "--type", "container", "pace-keeper-1"] -> inspect_json()
      end

      {:ok, %{route: old}} = Docker.connect("pace-keeper-1", exec: exec, epmd_port: epmd)

      # a newer route to the same node, to another address, made meanwhile
      :ok = EpmdRoutes.put(node, {10, 9, 9, 9}, 45_696)

      :ok = Docker.close(old)
      assert EpmdRoutes.get(node) == {{10, 9, 9, 9}, 45_696}
    end

    test "takes the cookie from RELEASE_COOKIE, then from the .erlang.cookie in the node's home" do
      on_exit(fn -> EpmdRoutes.delete(:"api@127.0.0.1") end)
      beam = "beam.smp -- -home /srv -name api@127.0.0.1"

      env_exec = fn
        ["top" | _] -> top([beam])
        ["inspect" | _] -> inspect_json(%{"Config" => %{"Env" => ["RELEASE_COOKIE=from-env"]}})
      end

      assert {:ok, %{cookie: :"from-env", route: route}} =
               Docker.connect("api", exec: env_exec, epmd_port: fake_epmd([{"api", 4000}]))

      # the first connect is done; a second one for the same container is a new try
      :ok = Docker.close(route)

      file_exec = fn
        ["top" | _] -> top([beam])
        ["inspect" | _] -> inspect_json()
        ["exec", "api", "cat", "/srv/.erlang.cookie"] -> {"from-file\n", 0}
      end

      assert {:ok, %{cookie: :"from-file"}} =
               Docker.connect("api", exec: file_exec, epmd_port: fake_epmd([{"api", 4000}]))
    end

    test "says the container could not be reached when its EPMD does not answer" do
      # a port nothing listens on: what an unroutable container IP looks like
      {:ok, listen} = :gen_tcp.listen(0, [])
      {:ok, closed} = :inet.port(listen)
      :gen_tcp.close(listen)

      exec = fn
        ["top" | _] -> top([@release_beam])
        ["inspect" | _] -> inspect_json()
      end

      assert {:error, {:docker_unreachable, "pace-keeper-1", "127.0.0.1", :econnrefused}} =
               Docker.connect("pace-keeper-1", exec: exec, epmd_port: closed)

      assert EpmdRoutes.get(:"pace_keeper@pace-keeper-1.pace-keeper.local") == nil
    end

    test "a container without a BEAM is an error" do
      exec = fn ["top" | _] -> top(["nginx: master process"]) end
      assert {:error, {:no_beam, "web"}} = Docker.connect("web", exec: exec)
    end
  end

  describe "find_container/2" do
    test "finds the container running a node" do
      exec = fn
        ["ps" | _] -> {"pk-1\tpk:1\npk-2\tpk:1\n", 0}
        ["top", "pk-1" | _] -> top(["beam.smp -- -name pk@pk-1.local"])
        ["top", "pk-2" | _] -> top(["beam.smp -- -name pk@pk-2.local"])
      end

      assert {:ok, "pk-2"} = Docker.find_container(:"pk@pk-2.local", exec)

      assert {:error, {:container_not_found, :"pk@pk-3.local"}} =
               Docker.find_container(:"pk@pk-3.local", exec)
    end
  end
end
