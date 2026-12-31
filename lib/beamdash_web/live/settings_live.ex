defmodule BeamdashWeb.SettingsLive do
  use Phoenix.LiveView
  alias Beamdash.{Connections, Format, Jev, Kubectl, LastConnection, Reports, Settings, Target}
  alias BeamdashWeb.PluginsSettings

  @impl true
  def mount(_, session, socket) do
    {:ok,
     socket
     |> assign(
       jev_enabled: Settings.jev_enabled?(),
       jev_backend: Jev.backend(),
       nx_on: Jev.configured?(:nx),
       models: Jev.configured_backends(),
       kev_port_error: nil,
       timezone_error: nil,
       rpc_timeout_error: nil,
       trace_timeout_error: nil,
       trace_call_limit_error: nil,
       ai_provider: Settings.ai_provider(),
       ai_notice: nil,
       ai_models: [],
       ai_loading: nil,
       auto_reconnect: Settings.auto_reconnect?(),
       multiple_connections: Settings.multiple_connections?(),
       same_application_only: Settings.same_application_only?(),
       docker_connections: Settings.docker_connections?(),
       snapshots_enabled: Settings.snapshots_enabled?(),
       saved_connections: saved(),
       browser: nil,
       source_dirs: Settings.source_dirs(),
       notebooks_dir: tilde(Settings.notebooks_dir()),
       source_dir_error: nil,
       source_form: %{"app" => "", "dir" => ""},
       report_clients: Reports.clients(),
       report_client_error: nil,
       new_report_token: nil,
       node_apps: node_apps(socket.assigns.conn.server)
     )
     |> assign_kubeconfig_dir(Settings.kubeconfig_dir())
     |> PluginsSettings.mount(session)}
  end

  @doc false
  # called by `BeamdashWeb.Connection` when a plugin is added, changed or removed
  def plugins_changed(socket, _event), do: PluginsSettings.refresh(socket)

  @doc false
  # called by `BeamdashWeb.Connection` when the directory changes in any tab
  def kubeconfig_dir_changed(socket, dir), do: assign_kubeconfig_dir(socket, dir)

  # the input shows `dir` with the home directory as `~`; the status line
  # says how many clusters the connection bar will offer from it.
  defp assign_kubeconfig_dir(socket, dir) do
    status =
      case Kubectl.list_kubeconfigs(dir) do
        {:ok, []} -> {:warn, "No config, .yaml or .yml kubeconfig files in this directory."}
        {:ok, [_]} -> {:ok, "1 cluster found."}
        {:ok, clusters} -> {:ok, "#{length(clusters)} clusters found."}
        {:error, reason} -> {:warn, Format.error(reason)}
      end

    assign(socket, kubeconfig_dir: tilde(dir), kubeconfig_status: status)
  end

  defp tilde(dir) do
    home = Path.expand("~")

    cond do
      dir == home -> "~"
      String.starts_with?(dir, home <> "/") -> "~" <> String.trim_leading(dir, home)
      true -> dir
    end
  end

  # the attached node's applications, suggested for a source folder
  defp node_apps(server) do
    with %{status: :connected, node: node} <- Target.status(server),
         {:ok, apps} when is_list(apps) <- Target.rpc(node, :application, :which_applications, []) do
      apps |> Enum.map(&Atom.to_string(elem(&1, 0))) |> Enum.sort()
    else
      _ -> []
    end
  end

  # nil: remembering is off in the configuration
  defp saved, do: if(LastConnection.path(), do: LastConnection.list())

  # The directory browser lists the local filesystem from the server: beamdash
  # runs on this machine, and a browser folder picker never reveals the full path.
  # Opens at `dir`, or its nearest existing parent. `for` is the field the
  # picked directory goes to: `:kubeconfig` or `:source`.
  defp browse(socket, dir, for) do
    dir = existing_dir(Path.expand(dir))

    {subdirs, error} =
      case File.ls(dir) do
        {:ok, names} ->
          {names |> Enum.filter(&File.dir?(Path.join(dir, &1))) |> Enum.sort(), nil}

        {:error, reason} ->
          {[], "Could not list this directory: #{inspect(reason)}"}
      end

    kubeconfigs =
      case for == :kubeconfig && Kubectl.list_kubeconfigs(dir) do
        {:ok, files} -> length(files)
        _ -> 0
      end

    assign(socket,
      browser: %{
        for: for,
        path: dir,
        label: tilde(dir),
        subdirs: subdirs,
        kubeconfigs: kubeconfigs,
        error: error
      }
    )
  end

  defp existing_dir(dir) do
    parent = Path.dirname(dir)
    if File.dir?(dir) or parent == dir, do: dir, else: existing_dir(parent)
  end

  defp disconnect_others(socket) do
    keep = socket.assigns.conn.server

    case for(
           %{server: server, node: node} <- Connections.list(),
           server != keep,
           do: {server, node}
         ) do
      [] ->
        socket

      removed ->
        for {server, _node} <- removed, do: Connections.remove(server)

        names =
          removed
          |> Enum.map(fn {_server, node} -> node end)
          |> Enum.reject(&is_nil/1)
          |> Enum.join(", ")

        notice =
          if names == "",
            do: "Multiple connections are off.",
            else: "Multiple connections are off. Disconnected #{names}."

        assign(socket, conn: Map.put(socket.assigns.conn, :notice, notice))
    end
  end

  @impl true
  def handle_event("plugin_" <> _ = event, params, socket),
    do: PluginsSettings.handle_event(event, params, socket)

  @impl true
  def handle_event("browse_kubeconfig_dir", _, socket) do
    {:noreply, browse(socket, Settings.kubeconfig_dir(), :kubeconfig)}
  end

  # opens at the folder typed, else the application's saved one, else home
  @impl true
  def handle_event("browse_source_dir", _, socket) do
    %{"app" => app, "dir" => dir} = socket.assigns.source_form

    start =
      cond do
        String.trim(dir) != "" -> dir
        dir = socket.assigns.source_dirs[String.trim(app)] -> dir
        true -> "~"
      end

    {:noreply, browse(socket, start, :source)}
  end

  @impl true
  def handle_event("browse_into", %{"name" => name}, %{assigns: %{browser: %{} = b}} = socket) do
    {:noreply, browse(socket, Path.join(b.path, name), b.for)}
  end

  @impl true
  def handle_event("browse_up", _, %{assigns: %{browser: %{} = b}} = socket) do
    {:noreply, browse(socket, Path.dirname(b.path), b.for)}
  end

  @impl true
  def handle_event("browse_pick", _, %{assigns: %{browser: %{for: :source} = b}} = socket) do
    form = Map.put(socket.assigns.source_form, "dir", tilde(b.path))
    {:noreply, assign(socket, browser: nil, source_form: form)}
  end

  @impl true
  def handle_event("browse_pick", _, %{assigns: %{browser: %{} = b}} = socket) do
    :ok = Settings.put_kubeconfig_dir(b.path)
    {:noreply, socket |> assign(browser: nil) |> assign_kubeconfig_dir(Settings.kubeconfig_dir())}
  end

  @impl true
  def handle_event("browse_close", _, socket), do: {:noreply, assign(socket, browser: nil)}

  @impl true
  def handle_event("set_kubeconfig_dir", %{"kubeconfig_dir" => dir}, socket) do
    dir = String.trim(dir)
    dir = if dir == "", do: Settings.default_kubeconfig_dir(), else: dir
    :ok = Settings.put_kubeconfig_dir(dir)
    {:noreply, assign_kubeconfig_dir(socket, Settings.kubeconfig_dir())}
  end

  @impl true
  def handle_event("reset_kubeconfig_dir", _, socket) do
    :ok = Settings.reset_kubeconfig_dir()
    {:noreply, assign_kubeconfig_dir(socket, Settings.kubeconfig_dir())}
  end

  def handle_event("set_notebooks_dir", %{"notebooks_dir" => dir}, socket) do
    dir = String.trim(dir)

    :ok =
      Settings.put_notebooks_dir(if(dir == "", do: Settings.default_notebooks_dir(), else: dir))

    {:noreply, assign(socket, notebooks_dir: tilde(Settings.notebooks_dir()))}
  end

  def handle_event("reset_notebooks_dir", _, socket) do
    :ok = Settings.reset_notebooks_dir()
    {:noreply, assign(socket, notebooks_dir: tilde(Settings.notebooks_dir()))}
  end

  # The page follows the change itself: the Syntax hook broadcasts it.
  def handle_event("set_timezone", %{"timezone" => zone}, socket) do
    case Settings.put_timezone(zone) do
      :ok ->
        {:noreply, assign(socket, timezone_error: nil)}

      {:error, :unknown_zone} ->
        {:noreply, assign(socket, timezone_error: "Unknown time zone #{zone}.")}
    end
  end

  def handle_event("reset_timezone", _, socket) do
    :ok = Settings.reset_timezone()
    {:noreply, assign(socket, timezone_error: nil)}
  end

  # what is typed, so a re-render (a picked folder) keeps it
  @impl true
  def handle_event("source_form", %{"app" => app, "dir" => dir}, socket),
    do: {:noreply, assign(socket, source_form: %{"app" => app, "dir" => dir})}

  @impl true
  def handle_event("add_source_dir", %{"app" => app, "dir" => dir}, socket) do
    {app, dir} = {String.trim(app), String.trim(dir)}

    error =
      cond do
        app == "" or dir == "" -> "Enter an application and a folder."
        not File.dir?(Path.expand(dir)) -> "No such folder: #{dir}"
        true -> nil
      end

    form =
      if error == nil do
        :ok = Settings.put_source_dir(app, dir)
        %{"app" => "", "dir" => ""}
      else
        %{"app" => app, "dir" => dir}
      end

    {:noreply,
     assign(socket,
       source_dirs: Settings.source_dirs(),
       source_dir_error: error,
       source_form: form
     )}
  end

  @impl true
  def handle_event("create_report_client", %{"name" => name}, socket) do
    case Reports.create_client(name) do
      {:ok, token} ->
        {:noreply,
         assign(socket,
           report_clients: Reports.clients(),
           report_client_error: nil,
           new_report_token: token
         )}

      {:error, message} ->
        {:noreply, assign(socket, report_client_error: message, new_report_token: nil)}
    end
  end

  def handle_event("revoke_report_client", %{"id" => id}, socket) do
    :ok = Reports.revoke_client(id)
    {:noreply, assign(socket, report_clients: Reports.clients(), new_report_token: nil)}
  end

  def handle_event("remove_source_dir", %{"app" => app}, socket) do
    :ok = Settings.delete_source_dir(app)
    {:noreply, assign(socket, source_dirs: Settings.source_dirs(), source_dir_error: nil)}
  end

  @impl true
  def handle_event("forget_connection", _, socket) do
    :ok = LastConnection.forget()
    :ok = BeamdashWeb.Connection.forget_typed()

    # empty the connection bar on this page too (other tabs on their next visit)
    socket =
      case socket.assigns[:conn] do
        %{status: :disconnected} = conn ->
          assign(socket, :conn, Map.merge(conn, %{node_input: "", cookie_input: ""}))

        %{} = conn ->
          assign(socket, :conn, Map.put(conn, :cookie_input, ""))

        nil ->
          socket
      end

    {:noreply, assign(socket, saved_connections: saved())}
  end

  @impl true
  def handle_event("toggle_multiple_connections", _, socket) do
    enabled = not Settings.multiple_connections?()
    :ok = Settings.put_multiple_connections(enabled)
    socket = assign(socket, multiple_connections: enabled)
    {:noreply, if(enabled, do: socket, else: disconnect_others(socket))}
  end

  # Only new connections are checked: turning it back on leaves the
  # connections already made alone, mixed or not.
  def handle_event("toggle_same_application_only", _, socket) do
    enabled = not Settings.same_application_only?()
    :ok = Settings.put_same_application_only(enabled)
    {:noreply, assign(socket, same_application_only: enabled)}
  end

  # Turning it off only hides the Docker tab, so connections made through
  # it are left alone. A bar that has the Docker tab open moves to Direct,
  # which is also what it opens on next time.
  def handle_event("toggle_docker_connections", _, socket) do
    enabled = not Settings.docker_connections?()
    :ok = Settings.put_docker_connections(enabled)
    conn = socket.assigns.conn

    method =
      if not enabled and conn.method == :docker do
        :ok = Settings.put_connection_method(:direct)
        :direct
      else
        conn.method
      end

    {:noreply,
     assign(socket,
       docker_connections: enabled,
       conn: Map.merge(conn, %{docker: enabled, method: method})
     )}
  end

  def handle_event("toggle_auto_reconnect", _, socket) do
    enabled = not Settings.auto_reconnect?()
    :ok = Settings.put_auto_reconnect(enabled)
    unless enabled, do: Target.stop_reconnect(socket.assigns.conn.server)
    {:noreply, assign(socket, auto_reconnect: enabled)}
  end

  def handle_event("toggle_snapshots", _, socket) do
    enabled = not Settings.snapshots_enabled?()
    :ok = Settings.put_snapshots_enabled(enabled)
    {:noreply, assign(socket, snapshots_enabled: enabled)}
  end

  @impl true
  def handle_event("toggle_jev", _, socket) do
    enabled = not Settings.jev_enabled?()
    :ok = Settings.put_jev_enabled(enabled)
    {:noreply, assign(socket, jev_enabled: enabled)}
  end

  def handle_event("set_kev_port", %{"port" => value}, socket) do
    case {String.trim(value), Jev.port(value)} do
      {"", _} ->
        :ok = Settings.put_kev_port(nil)
        {:noreply, assign(socket, kev_port_error: nil)}

      {_, nil} ->
        {:noreply, assign(socket, kev_port_error: "A port is a number from 1 to 65535.")}

      {_, port} ->
        :ok = Settings.put_kev_port(port)
        {:noreply, assign(socket, kev_port_error: nil)}
    end
  end

  def handle_event("set_rpc_timeout", %{"seconds" => value}, socket) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds in 1..120 ->
        :ok = Settings.put_rpc_timeout(seconds * 1000)
        {:noreply, assign(socket, rpc_timeout_error: nil)}

      _ ->
        {:noreply, assign(socket, rpc_timeout_error: "Wait a number of seconds from 1 to 120.")}
    end
  end

  def handle_event("set_trace_timeout", %{"seconds" => value}, socket) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds in 1..120 ->
        :ok = Settings.put_trace_timeout(seconds * 1000)
        {:noreply, assign(socket, trace_timeout_error: nil)}

      _ ->
        {:noreply, assign(socket, trace_timeout_error: "Wait a number of seconds from 1 to 120.")}
    end
  end

  def handle_event("set_trace_call_limit", %{"calls" => value}, socket) do
    case Integer.parse(String.trim(value)) do
      {calls, ""} when calls in 1..1_000_000 ->
        :ok = Settings.put_trace_call_limit(calls)
        {:noreply, assign(socket, trace_call_limit_error: nil)}

      _ ->
        {:noreply,
         assign(socket, trace_call_limit_error: "Enter a number of calls from 1 to 1,000,000.")}
    end
  end

  def handle_event("toggle_nx", _params, socket) do
    :ok = Settings.put_nx_enabled(not Jev.configured?(:nx))

    {:noreply,
     assign(socket,
       nx_on: Jev.configured?(:nx),
       models: Jev.configured_backends(),
       jev_backend: Jev.backend(),
       jev_enabled: Settings.jev_enabled?()
     )}
  end

  def handle_event("set_backend", %{"backend" => value}, socket) do
    case Enum.find(Jev.configured_backends(), &(Atom.to_string(&1) == value)) do
      nil ->
        {:noreply, socket}

      backend ->
        :ok = Settings.put_decision_backend(backend)
        {:noreply, assign(socket, jev_backend: backend)}
    end
  end

  def handle_event("save_ai_provider", %{"provider" => provider, "model" => model}, socket) do
    case Settings.put_ai_provider(provider, model) do
      :ok ->
        {:noreply,
         assign(socket, ai_provider: Settings.ai_provider(), ai_notice: "Settings saved.")}

      {:error, message} ->
        {:noreply, assign(socket, ai_notice: message)}
    end
  end

  def handle_event("edit_ai_provider", %{"provider" => provider, "model" => model}, socket) do
    changed = provider != socket.assigns.ai_provider["provider"]

    {:noreply,
     assign(socket,
       ai_provider: %{"provider" => provider, "model" => model},
       ai_models: if(changed, do: [], else: socket.assigns.ai_models),
       ai_loading: if(changed, do: nil, else: socket.assigns.ai_loading),
       ai_notice: if(changed, do: nil, else: socket.assigns.ai_notice)
     )}
  end

  def handle_event("load_ai_models", _, socket) do
    provider = socket.assigns.ai_provider["provider"]
    ref = make_ref()

    {:noreply,
     socket
     |> assign(ai_loading: ref, ai_notice: nil, ai_models: [])
     |> start_async({:ai_models, ref}, fn -> Beamdash.AIModels.list(provider) end)}
  end

  @impl true
  def handle_async({:ai_models, ref}, result, %{assigns: %{ai_loading: ref}} = socket) do
    case result do
      {:ok, {:ok, models}} ->
        {:noreply,
         assign(socket,
           ai_models: models,
           ai_loading: nil,
           ai_notice: "Found #{length(models)} models."
         )}

      {:ok, {:error, error}} ->
        {:noreply, assign(socket, ai_loading: nil, ai_notice: error)}

      _ ->
        {:noreply, assign(socket, ai_loading: nil, ai_notice: "Could not retrieve models.")}
    end
  end

  def handle_async({:ai_models, _}, _, socket), do: {:noreply, socket}

  # an install's progress and a rebuild's result
  @impl true
  def handle_info(message, socket), do: PluginsSettings.handle_info(message, socket)

  @impl true
  def render(assigns) do
    ~H"""
    <main class="wrap settings-page">
      <BeamdashWeb.Layouts.header
        active={:settings}
        syntax={@syntax}
        conn={assigns[:conn]}
        ask={assigns[:ask]}
        ask_on={BeamdashWeb.JevSection.ask_on?(assigns[:jev_enabled])}
        timezone={@timezone}
      />
      <h2>Settings</h2>
      <section class="mem-panel settings-card" aria-labelledby="conn-setting-heading">
        <h3 id="conn-setting-heading">Connection</h3>
        <div class="settings-toggle-row">
          <div>
            <strong>Remembered connections</strong>
            <p class="muted small" id="saved-connection">
              <%= cond do %>
                <% @saved_connections == nil -> %>
                  Remembering is turned off in the configuration.
                <% @saved_connections == [] -> %>
                  Nothing saved yet. A connection that works is kept in the connection bar,
                  also after beamdash restarts.
                <% true -> %>
                  {length(@saved_connections)} saved. Each one can be reconnected or deleted from
                  the connection bar. Saved cookies are kept there too.
              <% end %>
            </p>
          </div>
          <button
            :if={@saved_connections not in [nil, []]}
            type="button"
            id="forget-connection"
            class="secondary"
            phx-click="forget_connection"
          >
            Forget all
          </button>
        </div>
        <p :if={@saved_connections} class="muted small">
          Kept in <span class="mono">{LastConnection.path()}</span>, readable only by you.
        </p>
        <div class="settings-toggle-row">
          <div>
            <strong id="docker-setting-label">Docker connections</strong>
            <p id="docker-setting-help" class="muted small">
              Add a Docker tab to the connection bar, for connecting to Erlang and Elixir nodes
              in containers running on this machine. It needs a host that can reach container
              IPs, so Linux or WSL2, not Docker Desktop on macOS. Turning it off only hides the
              tab: connections made through it stay, and saved ones still connect from Saved.
            </p>
          </div>
          <button
            type="button"
            id="docker-connections"
            role="switch"
            aria-checked={to_string(@docker_connections)}
            aria-labelledby="docker-setting-label"
            aria-describedby="docker-setting-help"
            phx-click="toggle_docker_connections"
            class={["settings-switch", @docker_connections && "on"]}
          ><span class="settings-switch-knob" aria-hidden="true"></span></button>
          <span class="small" role="status">{if @docker_connections, do: "On", else: "Off"}</span>
        </div>
        <div class="settings-toggle-row">
          <div>
            <strong id="multiple-setting-label">Allow multiple connections</strong>
            <p id="multiple-setting-help" class="muted small">
              Stay connected to several nodes, such as several pods of one deployment, and
              switch between them in the connection bar. Off keeps one
              connection: connecting replaces the current one. Turning it off disconnects every
              node but the one you are looking at.
            </p>
          </div>
          <button
            type="button"
            id="multiple-connections"
            role="switch"
            aria-checked={to_string(@multiple_connections)}
            aria-labelledby="multiple-setting-label"
            aria-describedby="multiple-setting-help"
            phx-click="toggle_multiple_connections"
            class={["settings-switch", @multiple_connections && "on"]}
          ><span class="settings-switch-knob" aria-hidden="true"></span></button>
          <span class="small" role="status">{if @multiple_connections, do: "On", else: "Off"}</span>
        </div>
        <div :if={@multiple_connections} class="settings-toggle-row">
          <div>
            <strong id="same-app-setting-label">Same application only</strong>
            <p id="same-app-setting-help" class="muted small">
              Refuse a connection to a node of a different application than the ones already
              connected, so Compare and the combined logs always show one application. Off
              lets unrelated nodes be connected together, such as an app and the services
              it uses in a local Docker stack. Turning it on again leaves the current
              connections as they are.
            </p>
          </div>
          <button
            type="button"
            id="same-application-only"
            role="switch"
            aria-checked={to_string(@same_application_only)}
            aria-labelledby="same-app-setting-label"
            aria-describedby="same-app-setting-help"
            phx-click="toggle_same_application_only"
            class={["settings-switch", @same_application_only && "on"]}
          ><span class="settings-switch-knob" aria-hidden="true"></span></button>
          <span class="small" role="status">
            {if @same_application_only, do: "On", else: "Off"}
          </span>
        </div>
        <div class="settings-toggle-row">
          <div>
            <strong id="reconnect-setting-label">Reconnect automatically</strong>
            <p id="reconnect-setting-help" class="muted small">
              When the node goes down or its kubectl tunnel fails, connect again the same way:
              after 1, 2, 5 and 10 s, then every 15 s until it works. Ending the connection
              yourself, or connecting to another node, stops it.
            </p>
          </div>
          <button
            type="button"
            id="auto-reconnect"
            role="switch"
            aria-checked={to_string(@auto_reconnect)}
            aria-labelledby="reconnect-setting-label"
            aria-describedby="reconnect-setting-help"
            phx-click="toggle_auto_reconnect"
            class={["settings-switch", @auto_reconnect && "on"]}
          ><span class="settings-switch-knob" aria-hidden="true"></span></button>
          <span class="small" role="status">{if @auto_reconnect, do: "On", else: "Off"}</span>
        </div>
        <div class="settings-toggle-row">
          <div>
            <strong id="snapshots-setting-label">Collect snapshots</strong>
            <p id="snapshots-setting-help" class="muted small">
              While connected, sample the node every 30 seconds and keep its busiest and largest
              processes, with their details, for the Snapshots tab. Anomaly history is kept the
              same way. Off hides both tabs and stops those samples; logs are still kept.
            </p>
          </div>
          <button
            type="button"
            id="snapshots-enabled"
            role="switch"
            aria-checked={to_string(@snapshots_enabled)}
            aria-labelledby="snapshots-setting-label"
            aria-describedby="snapshots-setting-help"
            phx-click="toggle_snapshots"
            class={["settings-switch", @snapshots_enabled && "on"]}
          ><span class="settings-switch-knob" aria-hidden="true"></span></button>
          <span class="small" role="status">{if @snapshots_enabled, do: "On", else: "Off"}</span>
        </div>
        <form
          id="kubeconfig-dir-form"
          class="settings-toggle-row"
          phx-submit="set_kubeconfig_dir"
        >
          <div>
            <label for="kubeconfig-dir"><strong>Kubeconfig directory</strong></label>
            <p class="muted small" id="kubeconfig-dir-help">
              The kubectl connection offers one cluster per <span class="mono">.yaml</span>
              or <span class="mono">.yml</span> file in this directory.
            </p>
            <input
              type="text"
              id="kubeconfig-dir"
              name="kubeconfig_dir"
              class="mono settings-path"
              value={@kubeconfig_dir}
              placeholder="~/.kube"
              autocomplete="off"
              spellcheck="false"
              aria-describedby="kubeconfig-dir-help kubeconfig-dir-status"
            />
            <p
              id="kubeconfig-dir-status"
              role="status"
              class={["small", elem(@kubeconfig_status, 0) == :warn && "error"]}
            >
              {elem(@kubeconfig_status, 1)}
            </p>
          </div>
          <button type="submit">Save</button>
          <button
            type="button"
            id="browse-kubeconfig-dir"
            class="secondary"
            phx-click={
              if @browser && @browser.for == :kubeconfig,
                do: "browse_close",
                else: "browse_kubeconfig_dir"
            }
            aria-expanded={to_string(@browser != nil and @browser.for == :kubeconfig)}
            aria-controls="kubeconfig-browser"
          >
            Browse…
          </button>
          <button
            :if={@kubeconfig_dir != tilde(Settings.default_kubeconfig_dir())}
            type="button"
            id="reset-kubeconfig-dir"
            class="secondary"
            phx-click="reset_kubeconfig_dir"
          >
            Reset
          </button>
        </form>
        <.dir_browser
          :if={@browser && @browser.for == :kubeconfig}
          id="kubeconfig-browser"
          browser={@browser}
          label="Choose kubeconfig directory"
        />
        <p class="muted small">
          Applies at once to the connection bar in every open tab; resets to
          <span class="mono">{tilde(Settings.default_kubeconfig_dir())}</span> when beamdash restarts.
        </p>
      </section>
      <section class="mem-panel settings-card" aria-labelledby="notebooks-setting-heading">
        <h3 id="notebooks-setting-heading">Notebooks</h3>
        <form id="notebooks-dir-form" class="settings-toggle-row" phx-submit="set_notebooks_dir">
          <div>
            <label for="notebooks-dir"><strong>Notebook folder</strong></label>
            <p class="muted small" id="notebooks-dir-help">
              Imported and saved notebooks are stored in this folder on the Beamdash host.
            </p>
            <input
              id="notebooks-dir"
              name="notebooks_dir"
              class="mono settings-path"
              value={@notebooks_dir}
              placeholder="~/livebooks"
              aria-describedby="notebooks-dir-help"
              autocomplete="off"
              spellcheck="false"
            />
          </div>
          <button type="submit">Save</button>
          <button
            :if={@notebooks_dir != tilde(Settings.default_notebooks_dir())}
            type="button"
            class="secondary"
            phx-click="reset_notebooks_dir"
          >Reset</button>
        </form>
      </section>
      <section class="mem-panel settings-card" aria-labelledby="timezone-setting-heading">
        <h3 id="timezone-setting-heading">Time zone</h3>
        <form id="timezone-form" class="settings-toggle-row" phx-submit="set_timezone">
          <div>
            <label for="timezone-select"><strong>Show times in</strong></label>
            <p class="muted small" id="timezone-help">
              Every timestamp is shown in this zone. The default is this computer's zone
              ({Settings.system_timezone()}). Stored and exported times stay UTC.
            </p>
            <select id="timezone-select" name="timezone" aria-describedby="timezone-help">
              <option :for={zone <- Tzdata.zone_list()} value={zone} selected={zone == @timezone}>
                {zone}
              </option>
            </select>
            <p :if={@timezone_error} class="error small" role="alert">{@timezone_error}</p>
          </div>
          <button type="submit">Save</button>
          <button
            :if={@timezone != Settings.system_timezone()}
            type="button"
            class="secondary"
            phx-click="reset_timezone"
          >Use computer zone</button>
        </form>
      </section>
      <section class="mem-panel settings-card" aria-labelledby="report-clients-heading">
        <h3 id="report-clients-heading">Report clients</h3>
        <p class="muted small">
          Agents that publish triage reports to beamdash, such as the erlang-triage skill, send them
          to <span class="mono">POST /reports</span>
          with their token as <span class="mono">Authorization: Bearer</span>. Each client has its own token. It is
          shown once, when the client is created. Revoke a client to stop its token at once.
        </p>
        <ul :if={@report_clients != []} id="report-clients" class="settings-list">
          <li :for={client <- @report_clients} class="settings-toggle-row">
            <div>
              <strong>{client["name"]}</strong>
              <p class="mono small">{client["id"]}</p>
            </div>
            <button
              type="button"
              class="secondary"
              phx-click="revoke_report_client"
              phx-value-id={client["id"]}
              aria-label={"Revoke the report client #{client["name"]}"}
            >
              Revoke
            </button>
          </li>
        </ul>
        <div :if={@new_report_token} id="new-report-token" class="settings-toggle-row" role="status">
          <div>
            <strong>Token for the new client</strong>
            <p class="small">Copy it now. beamdash will not show it again.</p>
            <code class="mono">{@new_report_token}</code>
          </div>
        </div>
        <form id="report-client-form" class="settings-toggle-row" phx-submit="create_report_client">
          <div>
            <label for="report-client-name"><strong>Client name</strong></label>
            <input
              type="text"
              id="report-client-name"
              name="name"
              class="mono"
              placeholder="laptop-claude"
              autocomplete="off"
              spellcheck="false"
            />
            <p :if={@report_client_error} role="alert" class="small error">{@report_client_error}</p>
          </div>
          <button type="submit">Create</button>
        </form>
      </section>
      <section class="mem-panel settings-card" aria-labelledby="source-setting-heading">
        <h3 id="source-setting-heading">Module source</h3>
        <p class="muted small">
          A release (in a Kubernetes pod, say) usually has neither its modules' source files nor
          their debug info. Point an application at a folder with its source on this computer, and
          the Source button shows the matching file from there. It is the file as it is here, which
          may differ from the version the node runs.
        </p>
        <ul :if={@source_dirs != %{}} id="source-dirs" class="settings-list">
          <li :for={{app, dir} <- Enum.sort(@source_dirs)} class="settings-toggle-row">
            <div>
              <strong class="mono">{app}</strong>
              <p class="mono small">{tilde(dir)}</p>
              <p :if={not File.dir?(dir)} class="small error">This folder doesn't exist.</p>
            </div>
            <button
              type="button"
              class="secondary"
              phx-click="remove_source_dir"
              phx-value-app={app}
              aria-label={"Remove the source folder of #{app}"}
            >
              Remove
            </button>
          </li>
        </ul>
        <form
          id="source-dir-form"
          class="settings-toggle-row"
          phx-change="source_form"
          phx-submit="add_source_dir"
        >
          <div>
            <label for="source-app"><strong>Application</strong></label>
            <input
              type="text"
              id="source-app"
              name="app"
              value={@source_form["app"]}
              class="mono"
              list="source-app-options"
              placeholder="my_app"
              autocomplete="off"
              spellcheck="false"
            />
            <datalist id="source-app-options">
              <option :for={app <- @node_apps} value={app} />
            </datalist>
            <label for="source-dir"><strong>Source folder</strong></label>
            <input
              type="text"
              id="source-dir"
              name="dir"
              value={@source_form["dir"]}
              class="mono settings-path"
              placeholder="~/src/my_app"
              autocomplete="off"
              spellcheck="false"
            />
            <p :if={@source_dir_error} role="alert" class="small error">{@source_dir_error}</p>
          </div>
          <button type="submit">Add</button>
          <button
            type="button"
            id="browse-source-dir"
            class="secondary"
            phx-click={
              if @browser && @browser.for == :source, do: "browse_close", else: "browse_source_dir"
            }
            aria-expanded={to_string(@browser != nil and @browser.for == :source)}
            aria-controls="source-browser"
          >
            Browse…
          </button>
        </form>
        <.dir_browser
          :if={@browser && @browser.for == :source}
          id="source-browser"
          browser={@browser}
          label="Choose the source folder"
        />
      </section>
      <section
        :if={Jev.enabled_in_config?()}
        class="mem-panel settings-card"
        aria-labelledby="jev-setting-heading"
      >
        <h3 id="jev-setting-heading">Suggestions model</h3>
        <div
          :if={Beamdash.Insights.Model.available?() and not Jev.nx_disabled_in_config?()}
          class="settings-toggle-row"
        >
          <div>
            <strong id="nx-setting-label">Use beamdash's local model (Nx)</strong>
            <p id="nx-setting-help" class="muted small">
              A small model trained with Nx that runs inside beamdash: no API key, nothing sent
              anywhere, instant answers. It answers the panels' questions, not Ask. On by
              default; switching it is saved for the next start. NX_MODEL=false turns it off
              entirely.
            </p>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={to_string(@nx_on)}
            aria-labelledby="nx-setting-label"
            aria-describedby="nx-setting-help"
            phx-click="toggle_nx"
            class={["settings-switch", @nx_on && "on"]}
          ><span class="settings-switch-knob" aria-hidden="true"></span></button>
          <span class="small" role="status">{if @nx_on, do: "On", else: "Off"}</span>
        </div>
        <p :if={@models == []} class="muted small">
          No model configured: {if Jev.nx_disabled_in_config?(),
            do: "the local model is off (NX_MODEL=false); ",
            else: "turn on the local model above, or "}set TYPESAFE_API_KEY (Jev) or KEV_URL (Kev) in the environment and restart beamdash.
        </p>
        <div :if={@models != []}>
          <div :if={length(@models) > 1} class="settings-toggle-row">
            <div>
              <strong id="jev-backend-label">Model</strong>
              <p class="muted small">
                Jev is TypeSafe's hosted model; Kev a self-hosted one with the same API;
                Nx beamdash's own small model, run here (it cannot answer Ask).
                Saved for the next start; the next request goes to the one chosen.
              </p>
            </div>
            <div class="seg" role="radiogroup" aria-labelledby="jev-backend-label">
              <button
                :for={b <- @models}
                type="button"
                role="radio"
                aria-checked={to_string(@jev_backend == b)}
                class={["seg-btn", @jev_backend == b && "active"]}
                phx-click="set_backend"
                phx-value-backend={b}
              >
                {Jev.name(b)}
              </button>
            </div>
          </div>
          <form
            :if={Jev.configured?(:kev)}
            id="kev-port-form"
            class="settings-toggle-row"
            phx-submit="set_kev_port"
          >
            <div>
              <label for="kev-port"><strong>Kev port</strong></label>
              <p class="muted small">
                Port of the Kev server at {Jev.endpoint(:kev)}. Saved for the next start;
                empty goes back to KEV_URL or KEV_PORT.
              </p>
              <p :if={@kev_port_error} class="error small" role="alert">{@kev_port_error}</p>
            </div>
            <input
              id="kev-port"
              name="port"
              type="number"
              min="1"
              max="65535"
              value={Settings.kev_port() || Jev.kev_port()}
              class="mono settings-number"
            />
            <button type="submit" class="small-btn">Save</button>
          </form>
          <form id="rpc-timeout-form" class="settings-toggle-row" phx-submit="set_rpc_timeout">
            <div>
              <label for="rpc-timeout"><strong>Node call timeout</strong></label>
              <p class="muted small">
                How many seconds a page waits for the node before it gives up. Raise it
                for a slow or busy node.
              </p>
              <p :if={@rpc_timeout_error} class="error small" role="alert">{@rpc_timeout_error}</p>
            </div>
            <input
              id="rpc-timeout"
              name="seconds"
              type="number"
              min="1"
              max="120"
              value={div(Settings.rpc_timeout(), 1000)}
              class="mono settings-number"
            />
            <button type="submit" class="small-btn">Save</button>
          </form>
          <form id="trace-timeout-form" class="settings-toggle-row" phx-submit="set_trace_timeout">
            <div>
              <label for="trace-timeout"><strong>Trace call timeout</strong></label>
              <p class="muted small">
                How many seconds the module and application lists wait for the node before
                they give up. Raise it for a slow or busy node.
              </p>
              <p :if={@trace_timeout_error} class="error small" role="alert">
                {@trace_timeout_error}
              </p>
            </div>
            <input
              id="trace-timeout"
              name="seconds"
              type="number"
              min="1"
              max="120"
              value={div(Settings.trace_timeout(), 1000)}
              class="mono settings-number"
            />
            <button type="submit" class="small-btn">Save</button>
          </form>
          <form
            id="trace-call-limit-form"
            class="settings-toggle-row"
            phx-submit="set_trace_call_limit"
          >
            <div>
              <label for="trace-call-limit"><strong>Trace stop after</strong></label>
              <p class="muted small">
                How many calls a new trace records before it stops by itself. The trace tab
                starts with this value in its limit field.
              </p>
              <p :if={@trace_call_limit_error} class="error small" role="alert">
                {@trace_call_limit_error}
              </p>
            </div>
            <input
              id="trace-call-limit"
              name="calls"
              type="number"
              min="1"
              max="1000000"
              value={Settings.trace_call_limit()}
              class="mono settings-number"
            />
            <button type="submit" class="small-btn">Save</button>
          </form>
          <div class="settings-toggle-row">
            <div>
              <strong id="jev-setting-label">Enable {Jev.name(@jev_backend)} analysis</strong>
              <p id="jev-setting-help" class="muted small">
                Use {Jev.name(@jev_backend)} for investigation suggestions on the Processes and GC pages.
              </p>
            </div>
            <button
              type="button"
              role="switch"
              aria-checked={to_string(@jev_enabled)}
              aria-labelledby="jev-setting-label"
              aria-describedby="jev-setting-help"
              phx-click="toggle_jev"
              class={["settings-switch", @jev_enabled && "on"]}
            ><span class="settings-switch-knob" aria-hidden="true"></span></button>
            <span class="small" role="status">{if @jev_enabled, do: "Enabled", else: "Disabled"}</span>
          </div>
          <p :if={@jev_backend == :jev} class="guide small">
            When on, clicking Analyze in a process panel (Processes or GC tab) sends
            measurements computed from that process to TypeSafe's Jev model: trends, shares,
            status, OTP kind and rank on the node. Never names, pids, modules, stacks, messages
            or state. Nothing is sent while you only browse. TypeSafe's documentation does not
            state how long it keeps requests; calls may be charged.
          </p>
          <p :if={@jev_backend == :nx} class="guide small">
            When on, clicking Analyze in a process panel (Processes or GC tab) asks beamdash's own
            model, trained with Nx and run inside beamdash: nothing is sent anywhere and answers
            are instant. It knows the panels' fixed questions only; Ask needs Jev or Kev.
          </p>
          <p :if={@jev_backend == :kev} class="guide small">
            When on, clicking Analyze in a process panel (Processes or GC tab) sends
            measurements computed from that process to the Kev server at {Jev.endpoint(:kev)}:
            trends, shares, status, OTP kind and rank on the node. Never names, pids, modules,
            stacks, messages or state. Nothing is sent while you only browse.
          </p>
          <p class="muted small">
            Applies at once to every open tab. Until switched here, it is on only when a model
            is configured; the switch resets when beamdash restarts. Turning it off cancels
            pending results; requests already sent cannot be recalled.
          </p>
          <p class="muted small">
            {cond do
              @jev_backend == :nx ->
                "Local model #{Jev.model(:nx)}, trained with mix beamdash.nx_train."

              @jev_backend == :kev ->
                "Kev server #{Jev.endpoint(:kev)} · model #{Jev.model(:kev)}."

              Jev.configured?(:jev) ->
                "API key configured · model #{Jev.model(:jev)}."

              true ->
                "No API key. Set TYPESAFE_API_KEY in the environment and restart beamdash to use Jev."
            end}
            <span :if={not Jev.configured?(:kev)}>
              Set KEV_URL (or KEV_PORT, for a server on this machine) to try Kev instead.
            </span>
          </p>
        </div>
      </section>
      <section class="mem-panel settings-card" aria-labelledby="ai-provider-heading">
        <h3 id="ai-provider-heading">AI provider</h3>
        <p class="muted small">
          Save a provider and model for future AI analysis. Connecting these providers to Analyze is not yet implemented.
        </p>
        <form id="ai-provider-form" phx-change="edit_ai_provider" phx-submit="save_ai_provider">
          <label for="ai-provider">Provider</label>
          <select id="ai-provider" name="provider">
            <option
              :for={
                {value, label} <- [
                  {"none", "None"},
                  {"anthropic", "Claude (Anthropic)"},
                  {"openai", "ChatGPT (OpenAI API)"},
                  {"gemini", "Gemini (Google)"}
                ]
              }
              value={value}
              selected={@ai_provider["provider"] == value}
            >
              {label}
            </option>
          </select>
          <label for="ai-model">Model ID</label>
          <input
            id="ai-model"
            name="model"
            value={@ai_provider["model"]}
            maxlength="256"
            placeholder="Provider model ID"
            list="ai-model-list"
            autocomplete="off"
          />
          <datalist id="ai-model-list"><option :for={model <- @ai_models} value={model}></option></datalist>
          <button
            type="button"
            class="secondary"
            phx-click="load_ai_models"
            disabled={@ai_loading != nil or @ai_provider["provider"] == "none"}
          >{if @ai_loading, do: "Loading…", else: "Load models"}</button>
          <button type="submit">Save</button>
        </form>
        <p class="muted small">
          Configure credentials in the environment: ANTHROPIC_API_KEY, OPENAI_API_KEY, or GEMINI_API_KEY. Keys are not stored in settings.
        </p>
        <p :if={@ai_provider["provider"] == "gemini"} class="muted small">
          Without a Gemini API key, model lookup uses a Google account signed in with Google Cloud application-default credentials and the GOOGLE_CLOUD_PROJECT environment variable. Configure a Google Cloud project and OAuth client first; see <a
            href="https://ai.google.dev/gemini-api/docs/oauth"
            target="_blank"
            rel="noopener noreferrer"
          >Google's OAuth setup</a>.
        </p>
        <p :if={@ai_notice} role="status">{@ai_notice}</p>
      </section>
      <PluginsSettings.card
        parent_socket={if @plugin_settings_open, do: @socket}
        settings_open={@plugin_settings_open}
        plugins={@plugins}
        dir={@plugins_dir}
        spec={@plugin_spec}
        install={@plugin_install}
        confirm_remove={@plugin_confirm_remove}
        rebuilding={@plugin_rebuilding}
        notes={@plugin_notes}
        notice={@plugin_notice}
      />
    </main>
    """
  end

  attr :id, :string, required: true
  attr :browser, :map, required: true
  attr :label, :string, required: true

  # the directory browser, under the field it fills (`@browser.for`)
  defp dir_browser(assigns) do
    ~H"""
    <div id={@id} class="dir-browser" role="group" aria-label={@label}>
      <div class="dir-browser-head">
        <button
          type="button"
          id="browse-up"
          class="secondary"
          phx-click="browse_up"
          disabled={Path.dirname(@browser.path) == @browser.path}
          aria-label="Parent directory"
        >
          ↑ Up
        </button>
        <span class="mono dir-browser-path">{@browser.label}</span>
        <span :if={@browser.for == :kubeconfig} class="muted small" role="status">
          {case @browser.kubeconfigs do
            0 -> "no kubeconfig files here"
            1 -> "1 kubeconfig file here"
            n -> "#{n} kubeconfig files here"
          end}
        </span>
      </div>
      <p :if={@browser.error} class="small error">{@browser.error}</p>
      <ul class="dir-browser-list">
        <li :for={name <- @browser.subdirs}>
          <button
            type="button"
            class="dir-browser-entry mono"
            phx-click="browse_into"
            phx-value-name={name}
          >
            📁 {name}
          </button>
        </li>
        <li :if={@browser.subdirs == [] and !@browser.error} class="muted small">
          No subdirectories.
        </li>
      </ul>
      <div class="dir-browser-actions">
        <button type="button" id="browse-pick" phx-click="browse_pick">
          {if @browser.for == :source, do: "Use this folder", else: "Use this directory"}
        </button>
        <button type="button" class="secondary" phx-click="browse_close">Cancel</button>
      </div>
    </div>
    """
  end
end
