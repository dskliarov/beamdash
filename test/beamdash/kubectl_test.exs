defmodule Beamdash.KubectlTest do
  use ExUnit.Case, async: true

  alias Beamdash.Kubectl
  alias Beamdash.Kubectl.Tunnel

  describe "list_kubeconfigs/1" do
    test "lists config and .yaml/.yml files, sorted, as {name, path}" do
      dir = tmp_kube_dir()
      File.write!(Path.join(dir, "b-cluster.yaml"), "")
      File.write!(Path.join(dir, "a-cluster.yml"), "")
      File.write!(Path.join(dir, "config"), "")
      File.write!(Path.join(dir, "notes.txt"), "")

      assert {:ok,
              [
                %{name: "a-cluster", path: a_path},
                %{name: "b-cluster", path: b_path},
                %{name: "config", path: c_path}
              ]} = Kubectl.list_kubeconfigs(dir)

      assert a_path == Path.join(dir, "a-cluster.yml")
      assert b_path == Path.join(dir, "b-cluster.yaml")
      assert c_path == Path.join(dir, "config")
    end

    test "reports an error for a nonexistent directory" do
      assert {:error, {:kubeconfig_list_failed, :enoent}} =
               Kubectl.list_kubeconfigs(
                 Path.join(
                   System.tmp_dir!(),
                   "does-not-exist-#{System.unique_integer([:positive])}"
                 )
               )
    end
  end

  describe "find_pod/4" do
    @pods "rcl-memkv-0 10.244.0.5 rcl-memkv-0\nrcl-memkv-1 10.244.0.6 rcl-memkv-1\nother 10.244.0.7\n"

    test "matches a StatefulSet DNS name, taking the namespace from it" do
      exec = fn args ->
        assert ["get", "pods", "-n", "rcl-memkv", "-o", "jsonpath=" <> _] = args
        {@pods, 0}
      end

      node = :"app@rcl-memkv-1.rcl-memkv-headless.rcl-memkv.svc.cluster.local"
      assert {:ok, {"rcl-memkv", "rcl-memkv-1"}} = Kubectl.find_pod(nil, "default", node, exec)
    end

    test "matches a pod IP in the current namespace" do
      exec = fn ["get", "pods", "-n", "prod" | _] -> {@pods, 0} end
      assert {:ok, {"prod", "other"}} = Kubectl.find_pod(nil, "prod", :"app@10.244.0.7", exec)
    end

    test "matches a short host against the pod name" do
      exec = fn _args -> {@pods, 0} end

      assert {:ok, {"prod", "rcl-memkv-0"}} =
               Kubectl.find_pod(nil, "prod", :"app@rcl-memkv-0", exec)
    end

    test "passes --kubeconfig when a cluster is given" do
      exec = fn ["--kubeconfig", "/k.yaml" | _] -> {@pods, 0} end
      assert {:ok, _} = Kubectl.find_pod("/k.yaml", "prod", :app@other, exec)
    end

    test "reports a node no pod runs" do
      exec = fn _args -> {@pods, 0} end

      assert {:error, {:pod_not_found, :"app@10.9.9.9", "prod"}} =
               Kubectl.find_pod(nil, "prod", :"app@10.9.9.9", exec)
    end

    test "a non-zero exit is reported" do
      exec = fn _args -> {"forbidden\n", 1} end

      assert {:error, {:pod_list_failed, {1, "forbidden"}}} =
               Kubectl.find_pod(nil, "prod", :app@x, exec)
    end
  end

  describe "list_pods/3" do
    test "parses a jsonpath pod list" do
      exec = fn args ->
        assert args == ["get", "pods", "-n", "prod", "-o", "jsonpath={.items[*].metadata.name}"]
        {"my-pod-1 my-pod-2\n", 0}
      end

      assert {:ok, ["my-pod-1", "my-pod-2"]} = Kubectl.list_pods(nil, "prod", exec)
    end

    test "passes --kubeconfig when a cluster is given" do
      exec = fn
        ["--kubeconfig", "/home/me/.kube/prod.yaml", "config", "get-contexts", "-o", "name"] ->
          {"other\n", 0}

        args ->
          assert args == [
                   "--kubeconfig",
                   "/home/me/.kube/prod.yaml",
                   "get",
                   "pods",
                   "-n",
                   "prod",
                   "-o",
                   "jsonpath={.items[*].metadata.name}"
                 ]

          {"my-pod-1\n", 0}
      end

      assert {:ok, ["my-pod-1"]} = Kubectl.list_pods("/home/me/.kube/prod.yaml", "prod", exec)
    end

    test "reads the pods of the cluster picked in the UI, not the file's current context" do
      exec = fn
        ["--kubeconfig", "/kube/prod.yaml", "config", "get-contexts", "-o", "name"] ->
          {"other\nprod", 0}

        ["--kubeconfig", "/kube/prod.yaml", "--context", "prod", "get", "pods" | _] ->
          {"pod-a pod-b", 0}

        args ->
          flunk("unexpected kubectl call: #{inspect(args)}")
      end

      assert {:ok, ["pod-a", "pod-b"]} = Kubectl.list_pods("/kube/prod.yaml", "pace-keeper", exec)
    end

    test "a non-zero exit is reported" do
      exec = fn _args -> {"namespace not found", 1} end

      assert {:error, {:pod_list_failed, {1, "namespace not found"}}} =
               Kubectl.list_pods(nil, "prod", exec)
    end

    test "an exception from exec is caught and reported" do
      exec = fn _args -> raise "boom" end

      assert {:error, {:pod_list_failed, {:error, %RuntimeError{}}}} =
               Kubectl.list_pods(nil, "prod", exec)
    end
  end

  describe "image_repository/1" do
    test "drops the tag and the digest" do
      assert Kubectl.image_repository("registry:5000/team/api:1.4.2") == "registry:5000/team/api"

      assert Kubectl.image_repository("registry:5000/team/api@sha256:abc") ==
               "registry:5000/team/api"

      assert Kubectl.image_repository("registry:5000/team/api:1.4.2@sha256:abc") ==
               "registry:5000/team/api"
    end

    test "keeps a registry port and a bare image" do
      assert Kubectl.image_repository("registry:5000/app") == "registry:5000/app"
      assert Kubectl.image_repository("nginx") == "nginx"
      assert Kubectl.image_repository("nginx:1.25") == "nginx"
    end
  end

  describe "pod_image/5" do
    test "reads the named container's image, passing kubeconfig and namespace" do
      exec = fn args ->
        send(self(), {:args, args})
        {"registry:5000/team/api:1.4.2\n", 0}
      end

      assert {:ok, "registry:5000/team/api:1.4.2"} =
               Kubectl.pod_image("/kube/prod.yaml", "pace", "api-0", "api", exec)

      assert_received {:args, args}

      assert [
               "--kubeconfig",
               "/kube/prod.yaml",
               "-n",
               "pace",
               "get",
               "pod",
               "api-0",
               "-o",
               jsonpath
             ] =
               args

      assert jsonpath == ~s|jsonpath={.spec.containers[?(@.name=="api")].image}|
    end

    test "a single-container pod reads the only container" do
      exec = fn args ->
        assert List.last(args) == "jsonpath={.spec.containers[*].image}"
        {"api:1\n", 0}
      end

      assert {:ok, "api:1"} = Kubectl.pod_image(nil, "pace", "api-0", nil, exec)
    end

    test "a non-zero exit is an image lookup error with the kubectl output" do
      exec = fn _args -> {"Error from server (NotFound)\n", 1} end

      assert {:error, {:image_lookup_failed, {1, "Error from server (NotFound)"}}} =
               Kubectl.pod_image(nil, "pace", "api-0", nil, exec)
    end

    test "an empty image (no container matched) is an image lookup error" do
      exec = fn _args -> {"\n", 0} end

      assert {:error, {:image_lookup_failed, :no_image}} =
               Kubectl.pod_image(nil, "pace", "api-0", "gone", exec)
    end

    test "a raised exec is an image lookup error" do
      exec = fn _args -> raise "kubectl missing" end

      assert {:error, {:image_lookup_failed, {:error, %RuntimeError{}}}} =
               Kubectl.pod_image(nil, "pace", "api-0", nil, exec)
    end
  end

  describe "list_namespaces/2" do
    test "parses a jsonpath namespace list" do
      exec = fn args ->
        assert args == [
                 "--request-timeout=5s",
                 "get",
                 "namespaces",
                 "-o",
                 "jsonpath={.items[*].metadata.name}"
               ]

        {"default kube-system pace-keeper\n", 0}
      end

      assert {:ok, ["default", "kube-system", "pace-keeper"]} =
               Kubectl.list_namespaces(nil, exec)
    end

    test "lists the namespaces from the cluster's context without switching the file's current context" do
      test_pid = self()

      exec = fn args ->
        send(test_pid, {:kubectl, args})

        case args do
          ["--kubeconfig", _, "config", "get-contexts", "-o", "name"] -> {"other\nprod\n", 0}
          _ -> {"default\n", 0}
        end
      end

      assert {:ok, ["default"]} = Kubectl.list_namespaces("/home/me/.kube/prod.yaml", exec)

      assert_received {:kubectl,
                       [
                         "--kubeconfig",
                         "/home/me/.kube/prod.yaml",
                         "config",
                         "get-contexts",
                         "-o",
                         "name"
                       ]}

      assert_received {:kubectl,
                       [
                         "--kubeconfig",
                         "/home/me/.kube/prod.yaml",
                         "--context",
                         "prod",
                         "--request-timeout=5s",
                         "get",
                         "namespaces",
                         "-o",
                         "jsonpath={.items[*].metadata.name}"
                       ]}

      refute_received {:kubectl, [_, _, "config", "use-context" | _]}
    end

    test "a file without a context of the cluster's name lists from its own current context" do
      test_pid = self()

      exec = fn args ->
        send(test_pid, {:kubectl, args})

        case args do
          ["--kubeconfig", _, "config", "get-contexts", "-o", "name"] -> {"a\nb\n", 0}
          _ -> {"default\n", 0}
        end
      end

      assert {:ok, ["default"]} = Kubectl.list_namespaces("/home/me/.kube/config", exec)
      refute_received {:kubectl, ["--kubeconfig", _, "--context" | _]}
    end

    test "a failed context listing is reported and nothing is listed" do
      exec = fn args ->
        case args do
          ["--kubeconfig", _, "config", "get-contexts", "-o", "name"] ->
            {"unable to read kubeconfig", 1}

          _ ->
            flunk("namespaces must not be listed")
        end
      end

      assert {:error, {:context_list_failed, {1, "unable to read kubeconfig"}}} =
               Kubectl.list_namespaces("/home/me/.kube/prod.yaml", exec)
    end

    test "an exception while reading the contexts is reported as a context failure" do
      exec = fn _args -> raise "boom" end

      assert {:error, {:context_list_failed, {:error, %RuntimeError{}}}} =
               Kubectl.list_namespaces("/home/me/.kube/prod.yaml", exec)
    end

    test "a non-zero exit is reported" do
      exec = fn _args -> {"namespaces is forbidden", 1} end

      assert {:error, {:namespace_list_failed, {1, "namespaces is forbidden"}}} =
               Kubectl.list_namespaces(nil, exec)
    end

    test "an exception from exec is caught and reported" do
      exec = fn _args -> raise "boom" end

      assert {:error, {:namespace_list_failed, {:error, %RuntimeError{}}}} =
               Kubectl.list_namespaces(nil, exec)
    end
  end

  describe "list_containers/4" do
    test "parses a jsonpath container list" do
      exec = fn args ->
        assert args == [
                 "get",
                 "pod",
                 "-n",
                 "prod",
                 "my-pod",
                 "-o",
                 "jsonpath={.spec.containers[*].name}"
               ]

        {"gateway debug\n", 0}
      end

      assert {:ok, ["gateway", "debug"]} = Kubectl.list_containers(nil, "prod", "my-pod", exec)
    end

    test "passes --kubeconfig when a cluster is given" do
      exec = fn
        ["--kubeconfig", "/home/me/.kube/prod.yaml", "config", "get-contexts", "-o", "name"] ->
          {"other\n", 0}

        args ->
          assert args == [
                   "--kubeconfig",
                   "/home/me/.kube/prod.yaml",
                   "get",
                   "pod",
                   "-n",
                   "prod",
                   "my-pod",
                   "-o",
                   "jsonpath={.spec.containers[*].name}"
                 ]

          {"gateway\n", 0}
      end

      assert {:ok, ["gateway"]} =
               Kubectl.list_containers("/home/me/.kube/prod.yaml", "prod", "my-pod", exec)
    end

    test "a non-zero exit is reported" do
      exec = fn _args -> {"pod not found", 1} end

      assert {:error, {:container_list_failed, {1, "pod not found"}}} =
               Kubectl.list_containers(nil, "prod", "my-pod", exec)
    end

    test "an exception from exec is caught and reported" do
      exec = fn _args -> raise "boom" end

      assert {:error, {:container_list_failed, {:error, %RuntimeError{}}}} =
               Kubectl.list_containers(nil, "prod", "my-pod", exec)
    end
  end

  describe "list_binaries/5" do
    test "runs the discovery script and returns the sorted, de-duplicated paths" do
      exec = fn args ->
        assert ["exec", "-n", "prod", "my-pod", "--", "sh", "-c", script] = args
        assert script =~ "-root"
        assert script =~ "/app"
        {"/opt/my_app/bin/my_app\n/app/bin/my_app\n/opt/my_app/bin/my_app\n", 0}
      end

      assert {:ok, ["/app/bin/my_app", "/opt/my_app/bin/my_app"]} =
               Kubectl.list_binaries(nil, "prod", "my-pod", "", exec)
    end

    test "passes -c container when one is given" do
      exec = fn args ->
        assert [
                 "exec",
                 "-n",
                 "prod",
                 "my-pod",
                 "-c",
                 "gateway",
                 "--",
                 "sh",
                 "-c",
                 _script
               ] = args

        {"my_app\n", 0}
      end

      assert {:ok, ["my_app"]} = Kubectl.list_binaries(nil, "prod", "my-pod", "gateway", exec)
    end

    test "passes --kubeconfig when a cluster is given" do
      exec = fn
        ["--kubeconfig", "/home/me/.kube/prod.yaml", "config", "get-contexts", "-o", "name"] ->
          {"other\n", 0}

        args ->
          assert [
                   "--kubeconfig",
                   "/home/me/.kube/prod.yaml",
                   "exec",
                   "-n",
                   "prod",
                   "my-pod",
                   "--",
                   "sh",
                   "-c",
                   _script
                 ] = args

          {"my_app\n", 0}
      end

      assert {:ok, ["my_app"]} =
               Kubectl.list_binaries("/home/me/.kube/prod.yaml", "prod", "my-pod", "", exec)
    end

    test "sorts the names" do
      exec = fn _args -> {"zeta\nalpha\n", 0} end
      assert {:ok, ["alpha", "zeta"]} = Kubectl.list_binaries(nil, "prod", "my-pod", "", exec)
    end

    test "a non-zero exit is reported" do
      exec = fn _args -> {"No such file or directory\n", 1} end

      assert {:error, {:binary_list_failed, {1, "No such file or directory"}}} =
               Kubectl.list_binaries(nil, "prod", "my-pod", "", exec)
    end

    test "an exception from exec is caught and reported" do
      exec = fn _args -> raise "boom" end

      assert {:error, {:binary_list_failed, {:error, %RuntimeError{}}}} =
               Kubectl.list_binaries(nil, "prod", "my-pod", "", exec)
    end
  end

  describe "logs_args/5" do
    test "follow without kubeconfig or container" do
      assert Kubectl.logs_args(nil, "prod", "p", nil, follow: true) ==
               ["logs", "-n", "prod", "p", "--timestamps", "--tail=1000", "-f"]
    end

    test "kubeconfig, container and previous" do
      assert Kubectl.logs_args("/k.yaml", "prod", "p", "app", previous: true) ==
               [
                 "--kubeconfig",
                 "/k.yaml",
                 "logs",
                 "-n",
                 "prod",
                 "p",
                 "-c",
                 "app",
                 "--timestamps",
                 "--tail=1000",
                 "--previous"
               ]
    end

    test "an empty container is omitted and no mode adds nothing" do
      assert Kubectl.logs_args(nil, "prod", "p", "", []) ==
               ["logs", "-n", "prod", "p", "--timestamps", "--tail=1000"]
    end
  end

  describe "connect/6 discovery" do
    test "reads node and cookie from an Elixir-style rpc reply" do
      exec = fn
        ["exec", "-n", "prod", "my-pod", "--", "/app/bin/my_app", "rpc", expr] ->
          assert expr == "IO.puts(node()); IO.puts(:erlang.get_cookie())"
          {"app@10.0.0.5\nsecret_cookie\n", 0}
      end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        {:ok, fake_epmd(local, "app", 9999)}
      end

      assert {:ok, %{node: :"app@10.0.0.5", cookie: :secret_cookie, tunnel: %Tunnel{}}} =
               Kubectl.connect(nil, "prod", "my-pod", "", "my_app",
                 exec: exec,
                 open_forward: open_forward
               )
    end

    test "two pods with the same node name keep their own EPMD targets" do
      exec = fn args ->
        ip = if "pod-a" in args, do: "10.0.0.5", else: "10.0.0.6"
        {"app@#{ip}\nsecret_cookie\n", 0}
      end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        {:ok, fake_epmd(local, "app", 9999)}
      end

      connect = fn pod ->
        Kubectl.connect(nil, "prod", pod, "", "my_app", exec: exec, open_forward: open_forward)
      end

      {:ok, a} = connect.("pod-a")
      {:ok, b} = connect.("pod-b")
      key_a = {:beamdash_epmd, :target, ~c"app", ~c"10.0.0.5"}
      key_b = {:beamdash_epmd, :target, ~c"app", ~c"10.0.0.6"}

      assert a.tunnel.epmd_key == key_a
      assert b.tunnel.epmd_key == key_b
      assert is_integer(:persistent_term.get(key_a, nil))
      assert is_integer(:persistent_term.get(key_b, nil))

      Kubectl.close(a.tunnel)
      assert :persistent_term.get(key_a, nil) == nil
      assert is_integer(:persistent_term.get(key_b, nil))

      Kubectl.close(b.tunnel)
      assert :persistent_term.get(key_b, nil) == nil
    end

    test "passes -c container to exec when one is given" do
      exec = fn args ->
        assert args == [
                 "exec",
                 "-n",
                 "prod",
                 "my-pod",
                 "-c",
                 "gateway",
                 "--",
                 "/app/bin/my_app",
                 "rpc",
                 "IO.puts(node()); IO.puts(:erlang.get_cookie())"
               ]

        {"app@10.0.0.5\nsecret_cookie\n", 0}
      end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        {:ok, fake_epmd(local, "app", 9999)}
      end

      assert {:ok, %{node: :"app@10.0.0.5", cookie: :secret_cookie}} =
               Kubectl.connect(nil, "prod", "my-pod", "gateway", "my_app",
                 exec: exec,
                 open_forward: open_forward
               )
    end

    test "runs exec, port-forward and open_forward in the cluster picked in the UI, not the file's current context" do
      exec = fn
        ["--kubeconfig", "/kube/prod.yaml", "config", "get-contexts", "-o", "name"] ->
          {"other\nprod\n", 0}

        args ->
          assert ["--kubeconfig", "/kube/prod.yaml", "--context", "prod", "exec" | _] = args
          {"app@10.0.0.5\nsecret_cookie\n", 0}
      end

      open_forward = fn base, _ns, _pod, {local, _remote} ->
        assert base == ["--kubeconfig", "/kube/prod.yaml", "--context", "prod"]
        {:ok, fake_epmd(local, "app", 9999)}
      end

      progress = fn label, command -> send(self(), {:progress, label, command}) end

      assert {:ok, %{node: :"app@10.0.0.5", cookie: :secret_cookie}} =
               Kubectl.connect("/kube/prod.yaml", "prod", "my-pod", "", "my_app",
                 exec: exec,
                 open_forward: open_forward,
                 progress: progress
               )

      assert_received {:progress, "Forwarding the pod's EPMD port", command}
      assert command =~ "--context prod"
      assert command =~ "port-forward"
    end

    test "falls back to relx-style eval when the Elixir rpc fails" do
      exec = fn
        ["exec", "-n", "prod", "my-pod", "--", "/opt/my_app/bin/my_app", "rpc", _expr] ->
          {"Usage: my_app rpc [Mod [Fun [Args]]]]", 1}

        ["exec", "-n", "prod", "my-pod", "--", "/opt/my_app/bin/my_app", "eval", expr] ->
          assert expr == "{beamdash_discovery, node(), erlang:get_cookie()}."
          {"{beamdash_discovery,'app@10.0.0.5',secret_cookie}\n", 0}
      end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        {:ok, fake_epmd(local, "app", 9999)}
      end

      assert {:ok, %{node: :"app@10.0.0.5", cookie: :secret_cookie}} =
               Kubectl.connect(nil, "prod", "my-pod", "", "/opt/my_app/bin/my_app",
                 exec: exec,
                 open_forward: open_forward
               )
    end

    test "reports each step, with the kubectl command it runs where there is one" do
      exec = fn _args -> {"app@10.0.0.5\nsecret_cookie\n", 0} end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        {:ok, fake_epmd(local, "app", 9999)}
      end

      progress = fn label, command -> send(self(), {:progress, label, command}) end

      assert {:ok, _} =
               Kubectl.connect(nil, "prod", "my-pod", "", "/opt/my_app/bin/my_app",
                 exec: exec,
                 open_forward: open_forward,
                 progress: progress
               )

      assert_received {:progress, "Reading the node name and cookie from the pod",
                       "kubectl " <> _}

      assert_received {:progress, "Forwarding the pod's EPMD port", "kubectl " <> _}
      assert_received {:progress, "Reading the node's distribution port from EPMD", nil}
      assert_received {:progress, "Forwarding the node's distribution port", "kubectl " <> _}
    end

    test "accepts a relx eval reply wrapped in {ok, _}" do
      exec = fn
        [_, _, _, _, _, _, "rpc", _] -> {"", 1}
        [_, _, _, _, _, _, "eval", _] -> {"{ok, {beamdash_discovery,'app@h','c'}}\n", 0}
      end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        {:ok, fake_epmd(local, "app", 9999)}
      end

      assert {:ok, %{node: :app@h, cookie: :c}} =
               Kubectl.connect(nil, "prod", "my-pod", "", "/opt/my_app/bin/my_app",
                 exec: exec,
                 open_forward: open_forward
               )
    end

    test "reports an error when neither rpc flavor parses" do
      exec = fn _args -> {"not two lines", 0} end

      assert {:error, {:discovery_failed, _}} =
               Kubectl.connect(nil, "prod", "my-pod", "", "my_app",
                 exec: exec,
                 open_forward: fn _, _, _, _ -> flunk("not reached") end
               )
    end

    test "reports an error when kubectl exec itself fails" do
      exec = fn _args -> {"pod not found", 1} end

      assert {:error, {:discovery_failed, _}} =
               Kubectl.connect(nil, "prod", "my-pod", "", "my_app",
                 exec: exec,
                 open_forward: fn _, _, _, _ -> flunk("not reached") end
               )
    end

    test "reports an error when the epmd forward fails" do
      exec = fn _args -> {"app@10.0.0.5\nsecret_cookie\n", 0} end
      open_forward = fn _kc, _ns, _pod, _ports -> {:error, :kubectl_not_found} end

      assert {:error, :kubectl_not_found} =
               Kubectl.connect(nil, "prod", "my-pod", "", "my_app",
                 exec: exec,
                 open_forward: open_forward
               )
    end

    test "reports an error when the discovered node's name is not in the epmd reply" do
      exec = fn _args -> {"app@10.0.0.5\nsecret_cookie\n", 0} end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        {:ok, fake_epmd(local, "other_app", 9999)}
      end

      assert {:error, {:epmd_discovery_failed, {:not_found, "app"}}} =
               Kubectl.connect(nil, "prod", "my-pod", "", "my_app",
                 exec: exec,
                 open_forward: open_forward
               )
    end

    test "closes the epmd forward when the distribution port is not found" do
      exec = fn _args -> {"app@10.0.0.5\nsecret_cookie\n", 0} end

      open_forward = fn _kc, _ns, _pod, {local, _remote} ->
        fake_epmd(local, "other_app", 9999)
        port = Port.open({:spawn, "cat"}, [:binary])
        send(self(), {:forwarded, port})
        {:ok, port}
      end

      assert {:error, {:epmd_discovery_failed, _}} =
               Kubectl.connect(nil, "prod", "my-pod", "", "my_app",
                 exec: exec,
                 open_forward: open_forward
               )

      assert_received {:forwarded, port}
      assert Port.info(port) == nil
    end
  end

  describe "close/1" do
    test "is a no-op for nil" do
      assert :ok = Kubectl.close(nil)
    end
  end

  # A fresh, empty directory under the OS tmp dir, torn down after the test.
  defp tmp_kube_dir do
    dir = Path.join(System.tmp_dir!(), "beamdash-kube-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # A minimal fake epmd server bound to `local_port` that replies to one
  # NAMES_REQ with a single "name <name> at port <port>" line, matching the
  # real protocol closely enough for `Kubectl.connect/6`'s own client code.
  defp fake_epmd(local_port, name, dist_port) do
    {:ok, listen} =
      :gen_tcp.listen(local_port, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    parent = self()

    spawn(fn ->
      with {:ok, sock} <- :gen_tcp.accept(listen, 5_000),
           {:ok, <<1::16, ?n>>} <- :gen_tcp.recv(sock, 0, 5_000) do
        reply = <<4369::32>> <> "name #{name} at port #{dist_port}\n"
        :gen_tcp.send(sock, reply)
        :gen_tcp.close(sock)
      end

      :gen_tcp.close(listen)
      send(parent, :fake_epmd_done)
    end)

    make_ref()
  end

  describe "closing a tunnel" do
    test "erases its own EPMD entry, but keeps a newer tunnel's entry for the same node" do
      key = {:beamdash_epmd, :target, :"guard-test", "guard-host"}
      on_exit(fn -> :persistent_term.erase(key) end)

      tunnel = %Beamdash.Kubectl.Tunnel{
        epmd_port: nil,
        dist_port: nil,
        epmd_key: key,
        dist_local: 1000
      }

      # a newer tunnel to the same node has taken the key
      :persistent_term.put(key, 2000)
      assert :ok = Beamdash.Kubectl.close(tunnel)
      assert :persistent_term.get(key) == 2000

      # our own entry is erased
      :persistent_term.put(key, 1000)
      assert :ok = Beamdash.Kubectl.close(tunnel)
      assert :persistent_term.get(key, nil) == nil
    end
  end
end
