defmodule Beamdash.Settings do
  @moduledoc """
  UI settings shared by every page. beamdash is a single-user local tool,
  so one global value is enough. Changes are broadcast on the
  `"settings"` PubSub topic as `{:beamdash_syntax, syntax}`,
  `{:beamdash_jev, enabled}`, `{:beamdash_backend, backend}`,
  `{:beamdash_timezone, zone}` or `{:beamdash_kubeconfig_dir, dir}`.

  The syntax and Jev switch last for this VM's lifetime. The decision
  backend (Jev or Kev), the kubeconfig directory, the time zone,
  auto-reconnect, snapshot collection, local source folders and plugins' own
  settings are also saved, as JSON in `<user config dir>/beamdash/settings.json`
  (next to `Beamdash.LastConnection`'s file), so it is still chosen after a
  restart; `config :beamdash, :settings_file` points elsewhere, `false`
  turns saving off.
  """

  @key {__MODULE__, :syntax}
  @jev_key {__MODULE__, :jev_enabled}
  @backend_key {__MODULE__, :decision_backend}
  @nx_key {__MODULE__, :nx_enabled}
  @kev_port_key {__MODULE__, :kev_port}
  @rpc_timeout_key {__MODULE__, :rpc_timeout}
  @default_rpc_timeout 5_000
  @rpc_timeout_range 1_000..120_000
  @trace_timeout_key {__MODULE__, :trace_timeout}
  @default_trace_timeout 30_000
  @trace_timeout_range 1_000..120_000
  @trace_call_limit_key {__MODULE__, :trace_call_limit}
  @default_trace_call_limit 5
  @trace_call_limit_range 1..1_000_000
  @kube_key {__MODULE__, :kubeconfig_dir}
  @notebooks_key {__MODULE__, :notebooks_dir}
  @timezone_key {__MODULE__, :timezone}
  @kube_selection_key {__MODULE__, :kube_selection}
  @connection_method_key {__MODULE__, :connection_method}
  @reconnect_key {__MODULE__, :auto_reconnect}
  @multi_key {__MODULE__, :multiple_connections}
  @same_app_key {__MODULE__, :same_application_only}
  @docker_key {__MODULE__, :docker_connections}
  @snapshots_key {__MODULE__, :snapshots_enabled}
  @source_dirs_key {__MODULE__, :source_dirs}
  @ai_key {__MODULE__, :ai_provider}
  @syntaxes [:erlang, :elixir]

  def syntaxes, do: @syntaxes

  def default_notebooks_dir,
    do: Application.get_env(:beamdash, :notebooks_dir) || Path.expand("~/livebooks")

  def notebooks_dir do
    case :persistent_term.get(@notebooks_key, :unset) do
      :unset ->
        dir =
          case read()["notebooks_dir"] do
            value when is_binary(value) and value != "" -> Path.expand(value)
            _ -> default_notebooks_dir()
          end

        :persistent_term.put(@notebooks_key, dir)
        dir

      dir ->
        dir
    end
  end

  def put_notebooks_dir(dir) when is_binary(dir) do
    dir = dir |> String.trim() |> Path.expand()
    :persistent_term.put(@notebooks_key, dir)
    save("notebooks_dir", if(dir == default_notebooks_dir(), do: nil, else: dir))
    Phoenix.PubSub.broadcast(Beamdash.PubSub, "settings", {:beamdash_notebooks_dir, dir})
    :ok
  end

  def reset_notebooks_dir, do: put_notebooks_dir(default_notebooks_dir())

  @doc """
  The time zone every timestamp is shown in (IANA name, e.g. `Europe/Berlin`):
  the saved one, else the computer's. Stored times stay UTC.
  """
  def timezone do
    case :persistent_term.get(@timezone_key, :unset) do
      :unset ->
        zone =
          case read()["timezone"] do
            zone when is_binary(zone) and zone != "" -> if valid_zone?(zone), do: zone
            _ -> nil
          end

        zone = zone || system_timezone()
        :persistent_term.put(@timezone_key, zone)
        zone

      zone ->
        zone
    end
  end

  @doc """
  Saves the time zone, or follows the computer's again when it is the
  computer's zone. `{:error, :unknown_zone}` for a name the database does not have.
  """
  def put_timezone(zone) when is_binary(zone) do
    zone = String.trim(zone)

    if valid_zone?(zone) do
      :persistent_term.put(@timezone_key, zone)
      save("timezone", if(zone == system_timezone(), do: nil, else: zone))
      Phoenix.PubSub.broadcast(Beamdash.PubSub, "settings", {:beamdash_timezone, zone})
      :ok
    else
      {:error, :unknown_zone}
    end
  end

  def reset_timezone, do: put_timezone(system_timezone())

  @doc """
  The computer's time zone: the `TZ` variable, else the `/etc/localtime` link
  (macOS and Linux), else `/etc/timezone`, else `Etc/UTC`.
  """
  def system_timezone do
    Application.get_env(:beamdash, :system_timezone) ||
      [zone_from_env(), zone_from_localtime(), zone_from_etc()]
      |> Enum.find(&(is_binary(&1) and valid_zone?(&1)))
      |> Kernel.||("Etc/UTC")
  end

  defp zone_from_env do
    case System.get_env("TZ") do
      # POSIX: set but empty means UTC
      "" -> "Etc/UTC"
      # `:/usr/share/zoneinfo/Europe/Paris`, the same without `:`, or `Europe/Paris`
      ":" <> path -> zone_from_path(path) || path
      zone when is_binary(zone) -> zone_from_path(zone) || zone
      nil -> nil
    end
  end

  defp zone_from_localtime do
    case File.read_link("/etc/localtime") do
      {:ok, target} -> zone_from_path(target)
      _ -> nil
    end
  end

  defp zone_from_etc do
    case File.read("/etc/timezone") do
      {:ok, zone} -> String.trim(zone)
      _ -> nil
    end
  end

  # `/var/db/timezone/zoneinfo/Europe/Berlin` -> `Europe/Berlin`
  defp zone_from_path(path) do
    case String.split(path, "zoneinfo/", parts: 2) do
      [_, zone] -> zone
      _ -> nil
    end
  end

  defp valid_zone?(zone), do: match?({:ok, _}, DateTime.now(zone))

  @doc "The last selected connection method."
  def connection_method do
    case :persistent_term.get(@connection_method_key, :unset) do
      :unset ->
        method =
          case read()["connection_method"] do
            "kubectl" -> :kubectl
            "docker" -> :docker
            "saved" -> :saved
            _ -> :direct
          end

        :persistent_term.put(@connection_method_key, method)
        method

      method ->
        method
    end
  end

  def put_connection_method(method) when method in [:direct, :kubectl, :docker, :saved] do
    :persistent_term.put(@connection_method_key, method)
    save("connection_method", Atom.to_string(method))
  end

  @doc "The last Kubernetes connection form selections."
  def kube_selection do
    case :persistent_term.get(@kube_selection_key, :unset) do
      :unset ->
        saved = read()["kube_selection"]
        saved = if is_map(saved), do: saved, else: %{}

        selection =
          Map.new(~w(cluster namespace pod container binary), fn key ->
            value = saved[key]
            {key, if(is_binary(value), do: value, else: "")}
          end)

        :persistent_term.put(@kube_selection_key, selection)
        selection

      selection ->
        selection
    end
  end

  def put_kube_selection(selection) when is_map(selection) do
    saved =
      Map.new(~w(cluster namespace pod container binary), fn key ->
        value = selection[key]
        {key, if(is_binary(value), do: value, else: "")}
      end)

    :persistent_term.put(@kube_selection_key, saved)
    save("kube_selection", saved)
  end

  @doc "Saved AI provider and model. API credentials are read from the environment."
  def ai_provider do
    case :persistent_term.get(@ai_key, :unset) do
      :unset ->
        saved = read()["ai_provider"]
        config = if is_map(saved), do: saved, else: %{}

        provider =
          if config["provider"] in ~w(none anthropic openai gemini),
            do: config["provider"],
            else: "none"

        model =
          if is_binary(config["model"]) and byte_size(config["model"]) <= 256,
            do: config["model"],
            else: ""

        result = %{"provider" => provider, "model" => model}
        :persistent_term.put(@ai_key, result)
        result

      config ->
        config
    end
  end

  def put_ai_provider(provider, model) when is_binary(provider) and is_binary(model) do
    model = String.trim(model)

    if provider in ~w(none anthropic openai gemini) and byte_size(model) <= 256 do
      config = %{"provider" => provider, "model" => model}
      :persistent_term.put(@ai_key, config)
      save("ai_provider", config)
      :ok
    else
      {:error, "Choose a supported provider and a model name of at most 256 bytes."}
    end
  end

  @doc "`:erlang` (default) or `:elixir`."
  def syntax, do: :persistent_term.get(@key, :erlang)

  def put_syntax(syntax) when syntax in @syntaxes do
    :persistent_term.put(@key, syntax)
    Phoenix.PubSub.broadcast(Beamdash.PubSub, "settings", {:beamdash_syntax, syntax})
    :ok
  end

  @doc """
  Whether Jev analysis is enabled for this running instance. Until it is
  switched in Settings, it is on only when an API key is configured:
  setting `TYPESAFE_API_KEY` is the opt-in.
  """
  def jev_enabled? do
    case :persistent_term.get(@jev_key, :unset) do
      :unset -> Beamdash.Jev.available?()
      enabled -> enabled
    end
  end

  def put_jev_enabled(enabled) when is_boolean(enabled) do
    :persistent_term.put(@jev_key, enabled)
    Phoenix.PubSub.broadcast(Beamdash.PubSub, "settings", {:beamdash_jev, enabled})
    :ok
  end

  @doc """
  The decision backend chosen in Settings (`:jev`, `:kev` or `:nx`), or `nil`
  when none was chosen (`Beamdash.Jev.backend/0` then decides). Saved for
  the next start.
  """
  def decision_backend do
    case :persistent_term.get(@backend_key, :unset) do
      :unset ->
        backend =
          case read()["decision_backend"] do
            "jev" -> :jev
            "kev" -> :kev
            "nx" -> :nx
            _ -> nil
          end

        :persistent_term.put(@backend_key, backend)
        backend

      backend ->
        backend
    end
  end

  @doc "Chooses `:jev`, `:kev` or `:nx`; `nil` forgets the choice."
  def put_decision_backend(backend) when backend in [:jev, :kev, :nx, nil] do
    :persistent_term.put(@backend_key, backend)
    save("decision_backend", backend && Atom.to_string(backend))
    Phoenix.PubSub.broadcast(Beamdash.PubSub, "settings", {:beamdash_backend, backend})
    :ok
  end

  @doc """
  The port of Kev's server set in Settings, replacing the one in `KEV_URL`
  or `KEV_PORT` (see `Beamdash.Jev`), or `nil`. Saved for the next start.
  """
  def kev_port do
    case :persistent_term.get(@kev_port_key, :unset) do
      :unset ->
        port = Beamdash.Jev.port(read()["kev_port"])
        :persistent_term.put(@kev_port_key, port)
        port

      port ->
        port
    end
  end

  @doc "Sets Kev's port (1..65535); `nil` goes back to the configured one."
  def put_kev_port(port) when port == nil or (is_integer(port) and port in 1..65_535) do
    :persistent_term.put(@kev_port_key, port)
    save("kev_port", port)
    :ok
  end

  @doc """
  How long, in milliseconds, a call to the node may take before it is given
  up (see `Beamdash.Target.rpc/5`). Changing it applies to the next call.
  """
  def rpc_timeout do
    case :persistent_term.get(@rpc_timeout_key, :unset) do
      :unset ->
        ms = saved_rpc_timeout()
        :persistent_term.put(@rpc_timeout_key, ms)
        ms

      ms ->
        ms
    end
  end

  def put_rpc_timeout(ms) when is_integer(ms) and ms in @rpc_timeout_range do
    :persistent_term.put(@rpc_timeout_key, ms)
    save("rpc_timeout", if(ms == @default_rpc_timeout, do: nil, else: ms))
    :ok
  end

  @doc """
  How long, in milliseconds, a trace call to the node may take before it is
  given up: the module and application lists `Beamdash.NodeCache` reads. Its
  retries scale from it.
  """
  def trace_timeout do
    case :persistent_term.get(@trace_timeout_key, :unset) do
      :unset ->
        ms = saved_trace_timeout()
        :persistent_term.put(@trace_timeout_key, ms)
        ms

      ms ->
        ms
    end
  end

  def put_trace_timeout(ms) when is_integer(ms) and ms in @trace_timeout_range do
    :persistent_term.put(@trace_timeout_key, ms)
    save("trace_timeout", if(ms == @default_trace_timeout, do: nil, else: ms))
    :ok
  end

  @doc """
  How many calls a new trace records before it stops by itself, unless the
  trace tab's own limit field says otherwise.
  """
  def trace_call_limit do
    case :persistent_term.get(@trace_call_limit_key, :unset) do
      :unset ->
        n = saved_trace_call_limit()
        :persistent_term.put(@trace_call_limit_key, n)
        n

      n ->
        n
    end
  end

  def put_trace_call_limit(n) when is_integer(n) and n in @trace_call_limit_range do
    :persistent_term.put(@trace_call_limit_key, n)
    save("trace_call_limit", if(n == @default_trace_call_limit, do: nil, else: n))
    :ok
  end

  @doc """
  Whether beamdash's local model (Nx) was switched on (`true`) or off
  (`false`) in Settings, or `nil` when never switched: `NX_MODEL` then
  decides (see `Beamdash.Jev.configured?/1`). Saved for the next start.
  """
  def nx_enabled do
    case :persistent_term.get(@nx_key, :unset) do
      :unset ->
        enabled = if is_boolean(read()["nx_enabled"]), do: read()["nx_enabled"]
        :persistent_term.put(@nx_key, enabled)
        enabled

      enabled ->
        enabled
    end
  end

  @doc """
  Switches the local model on or off (`nil` goes back to `NX_MODEL`). Open
  tabs follow: the backend in use and whether suggestions show are
  broadcast as on any other change.
  """
  def put_nx_enabled(enabled) when is_boolean(enabled) or enabled == nil do
    :persistent_term.put(@nx_key, enabled)
    # false must be saved too: it overrides NX_MODEL=true
    save("nx_enabled", enabled)

    Phoenix.PubSub.broadcast(
      Beamdash.PubSub,
      "settings",
      {:beamdash_backend, Beamdash.Jev.backend()}
    )

    Phoenix.PubSub.broadcast(Beamdash.PubSub, "settings", {:beamdash_jev, jev_enabled?()})
    :ok
  end

  @doc """
  Directory whose kubeconfig files the connection bar offers as clusters
  (see `Beamdash.Kubectl.list_kubeconfigs/1`). Until changed in Settings it
  is the `:kubeconfig_dir` application env, or `~/.kube`.
  """
  def kubeconfig_dir do
    case :persistent_term.get(@kube_key, nil) do
      nil ->
        dir = saved_kubeconfig_dir() || default_kubeconfig_dir()
        :persistent_term.put(@kube_key, dir)
        dir

      dir ->
        dir
    end
  end

  def default_kubeconfig_dir,
    do: Application.get_env(:beamdash, :kubeconfig_dir, Path.expand("~/.kube"))

  @doc """
  Expands `dir` (`~` included), makes it the kubeconfig directory and saves
  it for the next start. The default directory is saved as "nothing chosen",
  so a later change of the default still applies.
  """
  def put_kubeconfig_dir(dir) when is_binary(dir) do
    dir = Path.expand(dir)
    :persistent_term.put(@kube_key, dir)
    save("kubeconfig_dir", if(dir == default_kubeconfig_dir(), do: nil, else: dir))
    Phoenix.PubSub.broadcast(Beamdash.PubSub, "settings", {:beamdash_kubeconfig_dir, dir})
    :ok
  end

  @doc "Goes back to the default kubeconfig directory (and forgets the saved one)."
  def reset_kubeconfig_dir, do: put_kubeconfig_dir(default_kubeconfig_dir())

  @doc """
  Whether a lost connection is tried again (see `Beamdash.Target`). Off
  until switched on in Settings; saved for the next start.
  """
  def auto_reconnect? do
    case :persistent_term.get(@reconnect_key, nil) do
      nil ->
        enabled = read()["auto_reconnect"] == true
        :persistent_term.put(@reconnect_key, enabled)
        enabled

      enabled ->
        enabled
    end
  end

  def put_auto_reconnect(enabled) when is_boolean(enabled) do
    :persistent_term.put(@reconnect_key, enabled)
    save("auto_reconnect", if(enabled, do: true))
    :ok
  end

  @doc """
  Whether several connections to one application may be open at once (see
  `Beamdash.Connections`). Off until switched on in Settings; saved for the
  next start.
  """
  def multiple_connections? do
    case :persistent_term.get(@multi_key, nil) do
      nil ->
        enabled = read()["multiple_connections"] == true
        :persistent_term.put(@multi_key, enabled)
        enabled

      enabled ->
        enabled
    end
  end

  def put_multiple_connections(enabled) when is_boolean(enabled) do
    :persistent_term.put(@multi_key, enabled)
    save("multiple_connections", if(enabled, do: true))
    :ok
  end

  @doc """
  Whether multiple connections must all be to the same application (see
  `Beamdash.Connections.check_application/2`). On by default: that is what
  the Compare page and the combined logs were built around. Turning it off
  lets unrelated nodes be connected side by side, an app and the services it
  talks to in one local Docker stack, say.

  It is saved only while off, as `"mixed_applications": true`, so a settings
  file from before this setting existed reads as on.
  """
  def same_application_only? do
    case :persistent_term.get(@same_app_key, nil) do
      nil ->
        enabled = read()["mixed_applications"] != true
        :persistent_term.put(@same_app_key, enabled)
        enabled

      enabled ->
        enabled
    end
  end

  def put_same_application_only(enabled) when is_boolean(enabled) do
    :persistent_term.put(@same_app_key, enabled)
    save("mixed_applications", if(enabled, do: nil, else: true))
    :ok
  end

  @doc """
  Whether the connection bar offers Docker as a connection method (see
  `Beamdash.Docker`). Off by default: few people connect to nodes in local
  containers, and it only works where the host can reach container IPs
  (Linux, including WSL2), so the tab would mostly be noise. Turning it off
  only hides the tab: connections made through it stay, and saved Docker
  connections still connect from the Saved tab.

  It is saved only while on, as `"docker_connections": true`.
  """
  def docker_connections? do
    case :persistent_term.get(@docker_key, nil) do
      nil ->
        enabled = read()["docker_connections"] == true
        :persistent_term.put(@docker_key, enabled)
        enabled

      enabled ->
        enabled
    end
  end

  def put_docker_connections(enabled) when is_boolean(enabled) do
    :persistent_term.put(@docker_key, enabled)
    save("docker_connections", if(enabled, do: true))
    :ok
  end

  @doc """
  Whether snapshot collection is on: `Beamdash.Sampler` stores process
  snapshots and anomaly history, and the Snapshots tab and the History tab
  are shown. Off until switched on in Settings; saved for the next start.
  """
  def snapshots_enabled? do
    case :persistent_term.get(@snapshots_key, nil) do
      nil ->
        enabled = read()["snapshots_enabled"] == true
        :persistent_term.put(@snapshots_key, enabled)
        enabled

      enabled ->
        enabled
    end
  end

  def put_snapshots_enabled(enabled) when is_boolean(enabled) do
    :persistent_term.put(@snapshots_key, enabled)
    save("snapshots_enabled", if(enabled, do: true))
    :ok
  end

  @doc """
  The clients allowed to publish reports (see `Beamdash.Reports`): maps with
  `"id"`, `"name"`, `"hash"` (the SHA-256 of the client's token, never the
  token itself) and `"created_at"`. Read from the file each time.
  """
  def report_clients do
    case read()["report_clients"] do
      clients when is_list(clients) -> Enum.filter(clients, &is_map/1)
      _ -> []
    end
  end

  def update_report_clients(fun) when is_function(fun, 1) do
    locked(fn ->
      clients = fun.(report_clients())
      write("report_clients", if(clients != [], do: clients))
    end)
  end

  @doc """
  Local folders holding applications' source code, `%{app_name => dir}`, for
  modules whose source isn't on the node (a release in a Kubernetes pod,
  say; see `Beamdash.LocalSource`). Saved for the next start.
  """
  def source_dirs do
    case :persistent_term.get(@source_dirs_key, nil) do
      nil ->
        dirs =
          case read()["source_dirs"] do
            %{} = saved -> for {app, dir} when is_binary(dir) <- saved, into: %{}, do: {app, dir}
            _ -> %{}
          end

        :persistent_term.put(@source_dirs_key, dirs)
        dirs

      dirs ->
        dirs
    end
  end

  @doc "Sets `app`'s source folder to `dir` (`~` expanded) and saves it."
  def put_source_dir(app, dir) when is_binary(app) and is_binary(dir) do
    put_source_dirs(Map.put(source_dirs(), app, Path.expand(dir)))
  end

  @doc "Forgets `app`'s source folder."
  def delete_source_dir(app) when is_binary(app) do
    put_source_dirs(Map.delete(source_dirs(), app))
  end

  defp put_source_dirs(dirs) do
    :persistent_term.put(@source_dirs_key, dirs)
    save("source_dirs", if(dirs != %{}, do: dirs))
    :ok
  end

  @doc """
  Plugin `plugin`'s saved value for `key` (see `Beamdash.Plugin.get_setting/3`),
  or `default`. Read from the file each time: plugins read them rarely.
  """
  def plugin_setting(plugin, key, default) when is_atom(plugin) and is_binary(key) do
    case read()["plugin_settings"] do
      %{} = all -> all |> Map.get(Atom.to_string(plugin), %{}) |> then(&Map.get(&1, key, default))
      _ -> default
    end
  end

  @doc "Saves plugin `plugin`'s `value` for `key`; `nil` removes it."
  def put_plugin_setting(plugin, key, value) when is_atom(plugin) and is_binary(key) do
    put_plugin_settings(plugin, %{key => value})
    :ok
  end

  @doc false
  def put_plugin_settings(plugin, changes) when is_atom(plugin) and is_map(changes) do
    locked(fn ->
      all =
        case read()["plugin_settings"] do
          %{} = all -> all
          _ -> %{}
        end

      name = Atom.to_string(plugin)

      own =
        Enum.reduce(changes, Map.get(all, name, %{}), fn
          {key, nil}, own when is_binary(key) -> Map.delete(own, key)
          {key, value}, own when is_binary(key) -> Map.put(own, key, value)
        end)

      all = if own == %{}, do: Map.delete(all, name), else: Map.put(all, name, own)
      persist("plugin_settings", if(all != %{}, do: all))
    end)
  end

  @doc "The file the settings are saved in, or `nil` when saving is off."
  def path do
    case Application.get_env(:beamdash, :settings_file) do
      false -> nil
      nil -> Path.join(:filename.basedir(:user_config, "beamdash"), "settings.json")
      path -> path
    end
  end

  @doc false
  # Drops the in-memory copy so the next read loads the file (tests).
  def reload do
    :persistent_term.erase(@backend_key)
    :persistent_term.erase(@nx_key)
    :persistent_term.erase(@kev_port_key)
    :persistent_term.erase(@kube_key)
    :persistent_term.erase(@notebooks_key)
    :persistent_term.erase(@timezone_key)
    :persistent_term.erase(@kube_selection_key)
    :persistent_term.erase(@connection_method_key)
    :persistent_term.erase(@reconnect_key)
    :persistent_term.erase(@multi_key)
    :persistent_term.erase(@same_app_key)
    :persistent_term.erase(@docker_key)
    :persistent_term.erase(@snapshots_key)
    :persistent_term.erase(@source_dirs_key)
    :persistent_term.erase(@ai_key)
    :persistent_term.erase(@rpc_timeout_key)
    :persistent_term.erase(@trace_timeout_key)
    :persistent_term.erase(@trace_call_limit_key)
    :ok
  end

  defp saved_rpc_timeout do
    case read()["rpc_timeout"] do
      ms when is_integer(ms) and ms in @rpc_timeout_range -> ms
      _ -> @default_rpc_timeout
    end
  end

  defp saved_trace_timeout do
    case read()["trace_timeout"] do
      ms when is_integer(ms) and ms in @trace_timeout_range -> ms
      _ -> @default_trace_timeout
    end
  end

  defp saved_trace_call_limit do
    case read()["trace_call_limit"] do
      n when is_integer(n) and n in @trace_call_limit_range -> n
      _ -> @default_trace_call_limit
    end
  end

  defp saved_kubeconfig_dir do
    case read()["kubeconfig_dir"] do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> nil
    end
  end

  # A missing, unreadable or broken file reads as no saved settings.
  defp read do
    with path when is_binary(path) <- path(),
         {:ok, json} <- File.read(path),
         {:ok, %{} = saved} <- Jason.decode(json) do
      saved
    else
      _ -> %{}
    end
  end

  # Other keys in the file are kept; `nil` removes `key`. Written to a temp
  # file then renamed, so a crash never leaves half a file. A failure to
  # save only loses the setting at the next start, so it is not an error.
  defp save(key, value), do: locked(fn -> write(key, value) end)

  defp write(key, value) do
    persist(key, value)
    :ok
  end

  defp persist(key, value) do
    with path when is_binary(path) <- path(),
         :ok <- File.mkdir_p(Path.dirname(path)),
         saved = if(value == nil, do: Map.delete(read(), key), else: Map.put(read(), key, value)),
         tmp = path <> ".tmp",
         :ok <- File.write(tmp, Jason.encode!(saved)),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      _ -> {:error, :unsaved}
    end
  end

  defp locked(fun), do: :global.trans({{__MODULE__, :file}, self()}, fun)
end
