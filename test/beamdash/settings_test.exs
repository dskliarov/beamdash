defmodule Beamdash.SettingsTest do
  use ExUnit.Case, async: false
  alias Beamdash.{Format, GCAdvisor, Settings}

  setup do
    previous = Settings.jev_enabled?()
    on_exit(fn -> Settings.put_jev_enabled(previous) end)
    Settings.put_jev_enabled(true)
    Beamdash.Test.Fixture.put_jev_config(api_key: "test-key")
  end

  test "notebook folder setting persists and can be reset" do
    on_exit(fn -> Settings.reset_notebooks_dir() end)
    assert :ok = Settings.reset_notebooks_dir()
    assert Settings.notebooks_dir() == Settings.default_notebooks_dir()
    path = Path.join(System.tmp_dir!(), "beamdash-notebook-setting")

    {:ok, socket} =
      BeamdashWeb.SettingsLive.mount(
        %{},
        %{},
        Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{})
      )

    {:noreply, socket} =
      BeamdashWeb.SettingsLive.handle_event(
        "set_notebooks_dir",
        %{"notebooks_dir" => path},
        socket
      )

    assert socket.assigns.notebooks_dir == path
    :ok = Settings.reload()
    assert Settings.notebooks_dir() == path
    {:noreply, _} = BeamdashWeb.SettingsLive.handle_event("reset_notebooks_dir", %{}, socket)
    assert Settings.notebooks_dir() == Settings.default_notebooks_dir()
  end

  test "AI provider settings persist without credentials and reject invalid providers" do
    previous = Settings.ai_provider()
    on_exit(fn -> Settings.put_ai_provider(previous["provider"], previous["model"]) end)
    assert :ok = Settings.put_ai_provider("anthropic", "example-model")
    assert {:error, _} = Settings.put_ai_provider("unknown", "model")
    Settings.reload()
    assert Settings.ai_provider() == %{"provider" => "anthropic", "model" => "example-model"}
    saved = Settings.path() |> File.read!() |> Jason.decode!()
    assert saved["ai_provider"] == Settings.ai_provider()
    conn = Plug.Test.conn(:get, "/settings") |> BeamdashWeb.Endpoint.call([])
    assert conn.resp_body =~ "Connecting these providers to Analyze is not yet implemented"
    assert conn.resp_body =~ "Claude (Anthropic)"
  end

  test "settings switch changes the shared value and broadcasts it" do
    Phoenix.PubSub.subscribe(Beamdash.PubSub, "settings")
    view = BeamdashWeb.SettingsLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    assert socket.assigns.jev_enabled
    {:noreply, socket} = view.handle_event("toggle_jev", %{}, socket)
    refute Settings.jev_enabled?()
    refute socket.assigns.jev_enabled
    assert_receive {:beamdash_jev, false}
    {:noreply, socket} = view.handle_event("toggle_jev", %{}, socket)
    assert Settings.jev_enabled?()
    assert socket.assigns.jev_enabled
    assert_receive {:beamdash_jev, true}
  end

  test "Reconnect automatically is off until switched on, and saved" do
    on_exit(fn -> :ok = Settings.put_auto_reconnect(false) end)
    :ok = Settings.put_auto_reconnect(false)
    view = BeamdashWeb.SettingsLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    refute socket.assigns.auto_reconnect

    {:noreply, socket} = view.handle_event("toggle_auto_reconnect", %{}, socket)
    assert socket.assigns.auto_reconnect
    assert %{"auto_reconnect" => true} = Settings.path() |> File.read!() |> Jason.decode!()
    :ok = Settings.reload()
    assert Settings.auto_reconnect?()

    html =
      socket.assigns
      |> Map.put(:syntax, :erlang)
      |> view.render()
      |> Phoenix.LiveViewTest.rendered_to_string()

    assert html =~ ~r/id="auto-reconnect"[^>]*role="switch"[^>]*aria-checked="true"/s

    {:noreply, socket} = view.handle_event("toggle_auto_reconnect", %{}, socket)
    refute socket.assigns.auto_reconnect
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "auto_reconnect")
  end

  test "same application only is on until switched off, and saved only while off" do
    on_exit(fn ->
      :ok = Settings.put_same_application_only(true)
      :ok = Settings.put_multiple_connections(false)
    end)

    :ok = Settings.put_multiple_connections(true)
    :ok = Settings.reload()
    assert Settings.same_application_only?()
    view = BeamdashWeb.SettingsLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    assert socket.assigns.same_application_only

    {:noreply, socket} = view.handle_event("toggle_same_application_only", %{}, socket)
    refute socket.assigns.same_application_only
    assert %{"mixed_applications" => true} = Settings.path() |> File.read!() |> Jason.decode!()
    :ok = Settings.reload()
    refute Settings.same_application_only?()

    html =
      socket.assigns
      |> Map.put(:syntax, :erlang)
      |> view.render()
      |> Phoenix.LiveViewTest.rendered_to_string()

    assert html =~ ~r/id="same-application-only"[^>]*role="switch"[^>]*aria-checked="false"/s

    {:noreply, socket} = view.handle_event("toggle_same_application_only", %{}, socket)
    assert socket.assigns.same_application_only
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "mixed_applications")

    # the switch is only offered while multiple connections are on
    html =
      socket.assigns
      |> Map.merge(%{syntax: :erlang, multiple_connections: false})
      |> view.render()
      |> Phoenix.LiveViewTest.rendered_to_string()

    refute html =~ ~s(id="same-application-only")
  end

  test "multiple connections is off until switched on, and saved" do
    on_exit(fn -> :ok = Settings.put_multiple_connections(false) end)
    :ok = Settings.put_multiple_connections(false)
    view = BeamdashWeb.SettingsLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    refute socket.assigns.multiple_connections

    {:noreply, socket} = view.handle_event("toggle_multiple_connections", %{}, socket)
    assert socket.assigns.multiple_connections
    assert %{"multiple_connections" => true} = Settings.path() |> File.read!() |> Jason.decode!()
    :ok = Settings.reload()
    assert Settings.multiple_connections?()

    html =
      socket.assigns
      |> Map.put(:syntax, :erlang)
      |> view.render()
      |> Phoenix.LiveViewTest.rendered_to_string()

    assert html =~ ~r/id="multiple-connections"[^>]*role="switch"[^>]*aria-checked="true"/s

    {:noreply, socket} = view.handle_event("toggle_multiple_connections", %{}, socket)
    refute socket.assigns.multiple_connections

    refute Map.has_key?(
             Settings.path() |> File.read!() |> Jason.decode!(),
             "multiple_connections"
           )
  end

  test "turning multiple connections off disconnects the other nodes and says which" do
    on_exit(fn ->
      for %{server: server} <- Beamdash.Connections.list(),
          server != Beamdash.Target,
          do: Beamdash.Connections.remove(server)

      Beamdash.Target.disconnect()
      :ok = Settings.put_multiple_connections(false)
    end)

    :ok = Settings.put_multiple_connections(true)
    {_peer1, node1} = Beamdash.Test.Fixture.start_peer()
    {_peer2, node2} = Beamdash.Test.Fixture.start_peer()
    {:ok, _} = Beamdash.Target.connect(Atom.to_string(node1), Beamdash.Test.Fixture.cookie())
    extra = Beamdash.Connections.target_for_connect()

    {:ok, _} =
      Beamdash.Target.connect(Atom.to_string(node2), Beamdash.Test.Fixture.cookie(), extra)

    view = BeamdashWeb.SettingsLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    socket =
      Phoenix.Component.assign(socket,
        conn: Map.put(socket.assigns.conn, :server, Beamdash.Target)
      )

    {:noreply, socket} = view.handle_event("toggle_multiple_connections", %{}, socket)

    refute socket.assigns.multiple_connections
    assert socket.assigns.conn.notice == "Multiple connections are off. Disconnected #{node2}."
    assert Beamdash.Connections.list() |> Enum.map(& &1.server) == [Beamdash.Target]
  end

  test "snapshot collection is off until switched on, and saved" do
    on_exit(fn -> :ok = Settings.put_snapshots_enabled(false) end)
    :ok = Settings.put_snapshots_enabled(false)
    view = BeamdashWeb.SettingsLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    refute socket.assigns.snapshots_enabled

    {:noreply, socket} = view.handle_event("toggle_snapshots", %{}, socket)
    assert socket.assigns.snapshots_enabled
    assert %{"snapshots_enabled" => true} = Settings.path() |> File.read!() |> Jason.decode!()
    :ok = Settings.reload()
    assert Settings.snapshots_enabled?()

    html =
      socket.assigns
      |> Map.put(:syntax, :erlang)
      |> view.render()
      |> Phoenix.LiveViewTest.rendered_to_string()

    assert html =~ ~r/id="snapshots-enabled"[^>]*role="switch"[^>]*aria-checked="true"/s

    {:noreply, socket} = view.handle_event("toggle_snapshots", %{}, socket)
    refute socket.assigns.snapshots_enabled
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "snapshots_enabled")
  end

  test "until switched, Jev is on only when an API key is configured" do
    :persistent_term.erase({Settings, :jev_enabled})
    assert Settings.jev_enabled?() == Beamdash.Jev.configured?()

    previous = Application.get_env(:beamdash, Beamdash.Jev, [])
    on_exit(fn -> Application.put_env(:beamdash, Beamdash.Jev, previous) end)
    Application.put_env(:beamdash, Beamdash.Jev, Keyword.put(previous, :api_key, "k"))
    assert Settings.jev_enabled?()
    Application.put_env(:beamdash, Beamdash.Jev, Keyword.put(previous, :api_key, nil))
    refute Settings.jev_enabled?()
    Settings.put_jev_enabled(true)
    assert Settings.jev_enabled?()
  end

  test "disabled setting blocks the API client even with a key" do
    Settings.put_jev_enabled(false)

    assert {:error, message} =
             GCAdvisor.analyze(%{},
               api_key: "test-key",
               request: fn _, _, _, _ -> flunk("Disabled Jev must not make a request") end
             )

    assert message =~ "off"
  end

  test "settings route renders an accessible switch and current state" do
    Settings.put_jev_enabled(false)
    conn = Plug.Test.conn(:get, "/settings") |> BeamdashWeb.Endpoint.call([])
    assert conn.status == 200
    assert conn.resp_body =~ ~s(role="switch")
    assert conn.resp_body =~ ~s(aria-checked="false")
    assert conn.resp_body =~ "Enable Jev analysis"
    assert conn.resp_body =~ "Disabled"
    refute conn.resp_body =~ ~s(id="main-nav")
  end

  test "source folders are saved, expanded, and still set after a restart" do
    on_exit(fn -> Settings.delete_source_dir("my_app") end)

    :ok = Settings.put_source_dir("my_app", "~/src/my_app")
    assert Settings.source_dirs()["my_app"] == Path.expand("~/src/my_app")

    Settings.reload()
    assert Settings.source_dirs()["my_app"] == Path.expand("~/src/my_app")

    :ok = Settings.delete_source_dir("my_app")
    Settings.reload()
    refute Map.has_key?(Settings.source_dirs(), "my_app")
  end

  test "the Module source card adds and removes a folder" do
    on_exit(fn -> Settings.delete_source_dir("my_app") end)
    dir = Path.join(System.tmp_dir!(), "beamdash-src-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    view = BeamdashWeb.SettingsLive

    socket =
      Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, source_form: %{}}
      })

    {:noreply, socket} =
      view.handle_event("add_source_dir", %{"app" => " my_app ", "dir" => dir <> "/nope"}, socket)

    assert socket.assigns.source_dir_error =~ "No such folder"
    refute Map.has_key?(Settings.source_dirs(), "my_app")

    {:noreply, socket} =
      view.handle_event("add_source_dir", %{"app" => "my_app", "dir" => dir}, socket)

    assert socket.assigns.source_dir_error == nil
    assert socket.assigns.source_dirs["my_app"] == dir

    {:noreply, socket} = view.handle_event("remove_source_dir", %{"app" => "my_app"}, socket)
    refute Map.has_key?(socket.assigns.source_dirs, "my_app")
  end

  test "Browse fills the source folder, keeping the application typed" do
    root =
      Path.join(System.tmp_dir!(), "beamdash-src-browse-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(root, "my_app/src"))
    on_exit(fn -> File.rm_rf!(root) end)

    view = BeamdashWeb.SettingsLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    # opens at the folder typed (its nearest existing parent)
    form = %{"app" => "my_app", "dir" => Path.join(root, "nope")}
    {:noreply, socket} = view.handle_event("source_form", form, socket)
    {:noreply, socket} = view.handle_event("browse_source_dir", %{}, socket)
    assert %{for: :source, path: ^root, subdirs: ["my_app"]} = socket.assigns.browser

    html =
      socket.assigns
      |> Map.put(:syntax, :erlang)
      |> view.render()
      |> Phoenix.LiveViewTest.rendered_to_string()

    assert html =~ ~s(id="source-browser")
    refute html =~ ~s(id="kubeconfig-browser")
    assert html =~ "Use this folder"
    refute html =~ "kubeconfig files here"

    {:noreply, socket} = view.handle_event("browse_into", %{"name" => "my_app"}, socket)
    {:noreply, socket} = view.handle_event("browse_pick", %{}, socket)
    assert socket.assigns.browser == nil
    assert socket.assigns.source_form == %{"app" => "my_app", "dir" => Path.join(root, "my_app")}

    # picking doesn't save; Add does, and empties the form
    refute Map.has_key?(Settings.source_dirs(), "my_app")
    on_exit(fn -> Settings.delete_source_dir("my_app") end)
    {:noreply, socket} = view.handle_event("add_source_dir", socket.assigns.source_form, socket)
    assert Settings.source_dirs()["my_app"] == Path.join(root, "my_app")
    assert socket.assigns.source_form == %{"app" => "", "dir" => ""}
  end

  test "plugin settings are kept per plugin, saved, and removed with nil" do
    on_exit(fn ->
      Beamdash.Plugin.put_setting(:plugin_a, "zoom", nil)
      Beamdash.Plugin.put_setting(:plugin_b, "zoom", nil)
    end)

    assert Beamdash.Plugin.get_setting(:plugin_a, "zoom", 100) == 100
    :ok = Beamdash.Plugin.put_setting(:plugin_a, "zoom", 150)
    :ok = Beamdash.Plugin.put_setting(:plugin_b, "zoom", %{"a" => [1, 2]})

    assert Beamdash.Plugin.get_setting(:plugin_a, "zoom", 100) == 150
    assert Beamdash.Plugin.get_setting(:plugin_b, "zoom") == %{"a" => [1, 2]}

    assert Jason.decode!(File.read!(Settings.path()))["plugin_settings"]["plugin_a"] == %{
             "zoom" => 150
           }

    :ok = Beamdash.Plugin.put_setting(:plugin_a, "zoom", nil)
    assert Beamdash.Plugin.get_setting(:plugin_a, "zoom", 100) == 100
    refute Map.has_key?(Jason.decode!(File.read!(Settings.path()))["plugin_settings"], "plugin_a")
  end

  describe "kubeconfig directory" do
    setup do
      on_exit(fn -> :ok = Settings.reset_kubeconfig_dir() end)
      dir = Path.join(System.tmp_dir!(), "beamdash-kube-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "defaults to ~/.kube" do
      :ok = Settings.reset_kubeconfig_dir()
      :ok = Settings.reload()
      assert Settings.kubeconfig_dir() == Path.expand("~/.kube")

      html =
        Plug.Test.conn(:get, "/settings") |> BeamdashWeb.Endpoint.call([]) |> Map.get(:resp_body)

      assert html =~ ~s(id="kubeconfig-dir")
      assert html =~ ~s(value="~/.kube")
    end

    test "saving lists clusters from the new directory and broadcasts it", %{dir: dir} do
      File.write!(Path.join(dir, "prod.yaml"), "")
      Phoenix.PubSub.subscribe(Beamdash.PubSub, "settings")
      view = BeamdashWeb.SettingsLive

      {:ok, socket} =
        view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

      {:noreply, socket} =
        view.handle_event("set_kubeconfig_dir", %{"kubeconfig_dir" => " #{dir} "}, socket)

      assert Settings.kubeconfig_dir() == dir
      assert socket.assigns.kubeconfig_status == {:ok, "1 cluster found."}
      assert_receive {:beamdash_kubeconfig_dir, ^dir}
      assert {:ok, [%{name: "prod"}]} = Beamdash.Kubectl.list_kubeconfigs()

      {:noreply, socket} = view.handle_event("reset_kubeconfig_dir", %{}, socket)
      assert Settings.kubeconfig_dir() == Path.expand("~/.kube")
      assert socket.assigns.kubeconfig_dir == "~/.kube"
    end

    test "the chosen directory is still chosen after a restart", %{dir: dir} do
      view = BeamdashWeb.SettingsLive

      {:ok, socket} =
        view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

      {:noreply, _} = view.handle_event("set_kubeconfig_dir", %{"kubeconfig_dir" => dir}, socket)

      # a restart: only the file is left
      :ok = Settings.reload()
      assert Settings.kubeconfig_dir() == dir

      {:ok, socket} =
        view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

      assert socket.assigns.kubeconfig_dir == dir

      # Reset forgets it, also across a restart
      {:noreply, _} = view.handle_event("reset_kubeconfig_dir", %{}, socket)
      :ok = Settings.reload()
      assert Settings.kubeconfig_dir() == Path.expand("~/.kube")
    end

    test "saving keeps the settings file's other keys and survives a broken file", %{dir: dir} do
      path = Settings.path()
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, ~s({"other": 1}))
      :ok = Settings.put_kubeconfig_dir(dir)
      assert %{"other" => 1, "kubeconfig_dir" => ^dir} = path |> File.read!() |> Jason.decode!()

      File.write!(path, "not json")
      :ok = Settings.reload()
      assert Settings.kubeconfig_dir() == Path.expand("~/.kube")
    end

    test "a missing directory is reported, not saved silently", %{dir: dir} do
      view = BeamdashWeb.SettingsLive

      {:ok, socket} =
        view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

      missing = Path.join(dir, "nope")

      {:noreply, socket} =
        view.handle_event("set_kubeconfig_dir", %{"kubeconfig_dir" => missing}, socket)

      assert {:warn, message} = socket.assigns.kubeconfig_status
      assert message =~ "enoent"
    end

    test "the directory browser walks local directories and picks one", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "clusters"))
      File.mkdir_p!(Path.join(dir, "other"))
      File.write!(Path.join(dir, "not-a-dir.yaml"), "")
      File.write!(Path.join([dir, "clusters", "prod.yaml"]), "")
      Settings.put_kubeconfig_dir(Path.join(dir, "missing/deeper"))

      view = BeamdashWeb.SettingsLive

      {:ok, socket} =
        view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

      assert socket.assigns.browser == nil

      # opens at the nearest existing parent of the current setting
      {:noreply, socket} = view.handle_event("browse_kubeconfig_dir", %{}, socket)
      assert socket.assigns.browser.path == dir
      assert socket.assigns.browser.subdirs == ["clusters", "other"]
      assert socket.assigns.browser.kubeconfigs == 1

      html =
        socket.assigns
        |> Map.put(:syntax, :erlang)
        |> view.render()
        |> Phoenix.LiveViewTest.rendered_to_string()

      assert html =~ ~s(id="kubeconfig-browser")
      assert html =~ ~s(phx-value-name="clusters")

      {:noreply, socket} = view.handle_event("browse_into", %{"name" => "clusters"}, socket)
      assert socket.assigns.browser.path == Path.join(dir, "clusters")
      assert socket.assigns.browser.subdirs == []

      {:noreply, socket} = view.handle_event("browse_up", %{}, socket)
      assert socket.assigns.browser.path == dir
      {:noreply, socket} = view.handle_event("browse_into", %{"name" => "clusters"}, socket)

      {:noreply, socket} = view.handle_event("browse_pick", %{}, socket)
      assert socket.assigns.browser == nil
      assert Settings.kubeconfig_dir() == Path.join(dir, "clusters")
      assert socket.assigns.kubeconfig_status == {:ok, "1 cluster found."}

      {:noreply, socket} = view.handle_event("browse_kubeconfig_dir", %{}, socket)
      {:noreply, socket} = view.handle_event("browse_close", %{}, socket)
      assert socket.assigns.browser == nil
      assert Settings.kubeconfig_dir() == Path.join(dir, "clusters")
    end

    test "the connection bar re-lists clusters when the directory changes", %{dir: dir} do
      File.write!(Path.join(dir, "staging.yml"), "")

      socket =
        Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{
          private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
        })

      {:cont, socket} = BeamdashWeb.Connection.on_mount(:default, %{}, %{}, socket)
      socket = Phoenix.Component.assign(socket, :conn, %{socket.assigns.conn | kube_pod: "old"})

      {:halt, socket} =
        BeamdashWeb.Connection.handle_info({:beamdash_kubeconfig_dir, dir}, socket)

      conn = socket.assigns.conn
      assert conn.kube_dir == dir
      assert [%{name: "staging"}] = conn.kube_clusters
      assert conn.kube_cluster == Path.join(dir, "staging.yml")
      assert conn.kube_pod == ""
    end
  end

  test "node call timeout applies at once, is saved, and the timeout message points to Settings" do
    on_exit(fn -> Settings.put_rpc_timeout(5_000) end)

    assert :ok = Settings.put_rpc_timeout(12_000)
    assert Settings.rpc_timeout() == 12_000
    assert Format.error({:error, {:error, {:erpc, :timeout}}}) =~ "Settings"

    Settings.reload()
    assert Settings.rpc_timeout() == 12_000
    assert %{"rpc_timeout" => 12_000} = Settings.path() |> File.read!() |> Jason.decode!()

    :ok = Settings.put_rpc_timeout(5_000)
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "rpc_timeout")

    {:ok, socket} =
      BeamdashWeb.SettingsLive.mount(
        %{},
        %{},
        Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{})
      )

    {:noreply, socket} =
      BeamdashWeb.SettingsLive.handle_event("set_rpc_timeout", %{"seconds" => "0"}, socket)

    assert socket.assigns.rpc_timeout_error =~ "1 to 120"
    assert Settings.rpc_timeout() == 5_000
  end

  test "trace call timeout defaults to 30 s, is saved, and resets to the default" do
    on_exit(fn -> Settings.put_trace_timeout(30_000) end)
    assert Settings.trace_timeout() == 30_000
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "trace_timeout")

    assert :ok = Settings.put_trace_timeout(45_000)
    Settings.reload()
    assert Settings.trace_timeout() == 45_000
    assert %{"trace_timeout" => 45_000} = Settings.path() |> File.read!() |> Jason.decode!()

    {:ok, socket} =
      BeamdashWeb.SettingsLive.mount(
        %{},
        %{},
        Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{})
      )

    {:noreply, socket} =
      BeamdashWeb.SettingsLive.handle_event("set_trace_timeout", %{"seconds" => "0"}, socket)

    assert socket.assigns.trace_timeout_error =~ "1 to 120"
    assert Settings.trace_timeout() == 45_000

    :ok = Settings.put_trace_timeout(30_000)
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "trace_timeout")
  end

  test "trace stop-after defaults to 5 calls, is saved, and resets to the default" do
    on_exit(fn -> Settings.put_trace_call_limit(5) end)
    assert Settings.trace_call_limit() == 5
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "trace_call_limit")

    assert :ok = Settings.put_trace_call_limit(50)
    Settings.reload()
    assert Settings.trace_call_limit() == 50
    assert %{"trace_call_limit" => 50} = Settings.path() |> File.read!() |> Jason.decode!()

    {:ok, socket} =
      BeamdashWeb.SettingsLive.mount(
        %{},
        %{},
        Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{})
      )

    {:noreply, socket} =
      BeamdashWeb.SettingsLive.handle_event("set_trace_call_limit", %{"calls" => "0"}, socket)

    assert socket.assigns.trace_call_limit_error =~ "1 to 1,000,000"
    assert Settings.trace_call_limit() == 50

    :ok = Settings.put_trace_call_limit(5)
    refute Map.has_key?(Settings.path() |> File.read!() |> Jason.decode!(), "trace_call_limit")
  end

  test "GC page disables analysis and clears old advice when Jev is switched off" do
    view = BeamdashWeb.GCLive

    {:ok, socket} =
      view.mount(%{}, %{}, Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{}))

    socket =
      Phoenix.Component.assign(socket,
        syntax: :erlang,
        selected: self(),
        detail: Beamdash.Test.Fixture.gc_detail(),
        advisor: %{title: "old advice"},
        advisor_evidence: %{old: true},
        samples: [%{offset_ms: 0}],
        events: [%{kind: :major, duration_us: 10, before: 100, after: 50}]
      )

    Settings.put_jev_enabled(false)
    socket = socket |> Phoenix.Component.assign(jev_enabled: false) |> view.jev_changed()
    assert socket.assigns.advisor == nil
    assert socket.assigns.advisor_evidence == nil
    assert socket.assigns.samples == [%{offset_ms: 0}]
    assert length(socket.assigns.events) == 1
    html = view.render(socket.assigns) |> Phoenix.LiveViewTest.rendered_to_string()
    refute html =~ "Jev"
    refute html =~ ~s(id="jev-gc")
    refute html =~ ~s(phx-click="analyze_gc")
    assert html =~ ~s(id="gc-force-collect")
  end
end
