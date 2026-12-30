defmodule Beamdash.Plugin do
  @moduledoc """
  The public API for beamdash plugins. A plugin adds pages to beamdash
  for one application (riak_core, say). It shows them in the Plugins menu
  while that application runs on the attached node.

  ## A plugin project

  A plugin is an ordinary Mix project:

      mix.exs                    app: :my_plugin, deps (see below)
      lib/my_plugin.ex           the entry module: use Beamdash.Plugin
      lib/my_plugin/*.ex         the pages: use Beamdash.Plugin.Page
      priv/static/plugin.css     optional

  The entry module declares the plugin's name, pages and main page:

      defmodule MyPlugin do
        use Beamdash.Plugin,
          name: "My app",
          pages: [
            {"overview", "Overview", MyPlugin.OverviewLive},
            {"workers", "Workers", MyPlugin.WorkersLive}
          ],
          main: "overview"
      end

  Each page is `{slug, label, module}`:

    * `slug` is the page's URL segment. It must match
      `\\A[a-z][a-z0-9_-]{0,31}\\z`, and it must be unique within the plugin.
    * `label` is a string. It is shown in the Plugins menu.
    * `module` is the page's LiveView, which uses `Beamdash.Plugin.Page`.

  The main page (`main`, a slug of `pages`; the first page by default) is
  also shown on the Apps tab, as a tab of each application the plugin
  supports.

  Bench drivers (the `:bench_drivers` option) are `{name, driver_module}`
  pairs. A driver module implements `Beamdash.Bench.Driver`; it is given a
  step whose `:args` are the JSON object typed on the Bench page, and returns
  `:ok` or `{:error, reason}` for each call. The Bench page lists the drivers
  of the active plugins, so a plugin's load runs against the node it is
  attached to, the same way its pages do.

  The applications the plugin supports, with their versions, are not
  options here. List them in `mix.exs` as `runtime: false` deps. beamdash
  reads the deps as data and never runs `mix.exs`:

      defp deps do
        [
          {:my_app, "~> 1.2", runtime: false},
          {:phoenix_live_view, "~> 1.0"},
          {:beamdash, path: "../beamdash", only: [:dev, :test], runtime: false}
        ]
      end

  The plugin is active while one of these applications runs on the attached
  node at a version that matches the requirement.

  ## Rules

    * Every module must be the entry module or nested under it
      (`MyPlugin.*`).
    * A plugin can only use libraries beamdash ships: Elixir, Phoenix,
      Phoenix LiveView, Jason and so on.
    * Code on the attached node can only be called with `rpc/5`, for example
      `Beamdash.Plugin.rpc(:my_app_server, :status, [])`. A direct call like
      `:my_app_server.status()` would run inside beamdash, where that module
      doesn't exist, and the install refuses it.
    * CSS goes in `priv/static/plugin.css`. It is loaded on the plugin's
      pages only. Prefix the class names with the plugin's app name.

  ## Installed plugin settings

  To offer a Settings button under Settings → Plugins, include one module
  using `Phoenix.LiveView` that exports the marker `def __beamdash_settings__, do: true`.
  The host checks for the export without calling it. This child view mounts
  on demand even without a target connection. It has no plugin page session.
  Read preferences with `get_setting/3` and save a form with `put_settings/2`.

  ## Keeping history

  `get_setting/3` and `put_setting/3` keep a few preferences. For history
  (events, samples, an audit log), a plugin stores rows in beamdash's event
  store with `record/4` and reads them back with `query/3`. Each plugin's
  rows are kept apart by its app name and a `kind` of its choosing, for 30
  days and at most 100,000 rows per plugin (`config :beamdash, :retention,
  plugin_events: %{max_age_days: ..., max_rows: ...}`).

  A page records only while it is open. To record whatever page is open,
  declare collectors (the `:collectors` option): beamdash calls each one
  on its interval while the plugin is active, with the state its previous
  call returned, so it can store what changed since then.

      use Beamdash.Plugin,
        name: "My app",
        pages: [{"overview", "Overview", MyPlugin.OverviewLive}],
        collectors: [{"workers", 10_000, {MyPlugin.Collect, :workers}}]

      def workers(previous) do
        with {:ok, now} <- Beamdash.Plugin.rpc(:my_app_server, :workers, []) do
          for w <- now -- (previous || []), do: ...
          Beamdash.Plugin.record(:my_plugin, "workers", rows)
          {:ok, now}
        end
      end

  The event store can be switched off (`config :beamdash, :store_file,
  false`). Then `record/4` and `query/3` return `{:error, :disabled}` and
  collectors don't run. Older beamdash builds have neither: check
  `function_exported?(Beamdash.Plugin, :record, 4)`.

  ## Several connections

  With multiple connections on (see `Beamdash.Settings`), beamdash can be
  connected to nodes of different applications at once, say a gateway and
  a few pace-keeper nodes. `Beamdash.Connections.connected/0` lists them
  all, so a plugin that walks it would also call its rpcs on nodes that
  don't run its application. `connections/2` lists only the connections
  whose node runs one of the applications the plugin supports, at a
  version its `mix.exs` accepts:

      for %{server: server, node: node} <- Beamdash.Plugin.connections(:my_plugin) do
        Beamdash.Plugin.rpc(:my_app_server, :status, [], 5_000, target: server)
      end

  It is opt in: `Beamdash.Connections.connected/0` keeps listing every
  connection. Older beamdash builds don't have it: check
  `function_exported?(Beamdash.Plugin, :connections, 2)`.
  """

  alias Beamdash.{Apps, Connections, Plugins, Store, Target}
  alias Beamdash.Plugins.Compat

  @options [:name, :pages, :main, :mcp_tools, :collectors, :bench_drivers]
  @options_text ":name, :pages, :main, :mcp_tools, :collectors and :bench_drivers"
  @min_collector_ms 1_000
  @max_event_bytes 65_536
  @max_query_rows 10_000
  @required [:name, :pages]

  @doc """
  Declares the calling module as a plugin's entry module.

  Options:

    * `:name` (required): the plugin's display name, a string.
    * `:pages` (required): a list of `{slug, label, module}` tuples.
    * `:main`: the slug of the main page, one of `:pages`. Defaults to the
      first page.
    * `:mcp_tools`: read-only tools for beamdash's MCP endpoint, as
      `{name, description, input_schema, {module, fun}}`. `fun/1` takes the
      call's arguments (a map) and returns `{:ok, data}` or `{:error, message}`.
      The tool is offered as `<app>.<name>` while the plugin is active.
    * `:collectors`: functions beamdash calls on an interval while the
      plugin is active and the event store is on, as
      `{name, interval_ms, {module, fun}}` (at least #{@min_collector_ms} ms).
      `fun/1` takes the state its previous call returned (`nil` at first,
      and again after the attached node changes) and returns `{:ok, state}`;
      anything else, a raise or a call that takes longer than the interval
      (at most 60 s) keeps the previous state. A collector stores what it
      finds with `record/4`. One call of a collector runs at a time, and the
      next starts `interval_ms` after the previous one ended.

  Defines `__beamdash_plugin__/0`, which returns
  `%{name: name, pages: [%{slug: slug, label: label, module: module}],
  main: slug, mcp_tools: [...], collectors: [%{name: name, interval: ms,
  call: {module, fun}}]}`.

  The options are checked at compile time. They must be literals, apart from
  aliases for the page modules. The page modules don't need to be compiled
  yet. Supported applications go in `mix.exs` as `runtime: false` deps, not
  here.

      use Beamdash.Plugin,
        name: "riak_core",
        pages: [{"ring", "Ring", RiakCorePlugin.RingLive}],
        main: "ring"
  """
  defmacro __using__(opts) do
    declaration = declaration!(opts, __CALLER__)

    quote do
      @doc false
      def __beamdash_plugin__, do: unquote(Macro.escape(declaration))
    end
  end

  @doc """
  Calls `mod.fun(args)` on the attached node.

  Returns `{:ok, result}`, or `{:error, {kind, reason}}` when the call
  raises, exits or times out (`timeout` is in milliseconds). Returns
  `{:error, :not_connected}` when no node is attached, or when the target
  server isn't running or doesn't answer (it can be busy connecting).
  `opts` takes `target:`, the `Beamdash.Target` server to use. Pages pass
  `@beamdash_target` there.
  """
  @spec rpc(module(), atom(), list(), timeout(), keyword()) ::
          {:ok, term()} | {:error, :not_connected | term()}
  def rpc(mod, fun, args, timeout \\ 5_000, opts \\ [])
      when is_atom(mod) and is_atom(fun) and is_list(args) and is_list(opts) do
    case __current_node__(Keyword.get(opts, :target, Target)) do
      nil -> {:error, :not_connected}
      node -> Target.rpc(node, mod, fun, args, timeout)
    end
  end

  @doc "Whether application `app` is running on the attached node."
  @spec app_running?(atom(), GenServer.server()) :: boolean()
  def app_running?(app, target \\ Target), do: app_version(app, target) != :not_running

  @doc """
  The connected connections whose node runs one of the applications that
  plugin `app` (the plugin's own app name, such as `:my_plugin`) supports,
  at a version its `mix.exs` accepts. They are the same maps as
  `Beamdash.Connections.connected/0` returns (`%{server, node, status,
  reconnecting, identity}`), in the same order. Returns `[]` when no such
  plugin is installed.

  This doesn't call every node each time. beamdash reads the running
  applications of each connection every 10 seconds and this function
  uses those, so an application started or stopped on a node shows up
  here within that time. Only a node connected since the last read is
  asked right away, here. A node that doesn't answer counts as running
  nothing until the next read.

  `opts` take `plugins:`, the `Beamdash.Plugins` server, and
  `connections:`, a function that lists the connections instead of
  `Beamdash.Connections.connected/0`. Both are there for tests.
  """
  @spec connections(atom(), keyword()) :: [map()]
  def connections(app, opts \\ []) when is_atom(app) and is_list(opts) do
    plugins = Keyword.get(opts, :plugins, Plugins)
    list_connections = Keyword.get(opts, :connections, &Connections.connected/0)

    case Plugins.connection_info(plugins, app) do
      {:ok, supports, apps} ->
        connected = list_connections.()
        apps = Map.merge(apps, read_missing(plugins, connected, apps))

        Enum.filter(connected, fn %{node: node} ->
          Compat.status(supports, Map.get(apps, node, [])) == :active
        end)

      :error ->
        []
    end
  end

  # Reads the running applications of the nodes the plugins server hasn't
  # seen yet, in parallel, and hands them to it so the next call finds them.
  # A node that fails to answer is recorded as running nothing, so the next
  # call doesn't wait on it again; the next sweep reads it afresh.
  defp read_missing(plugins, connected, apps) do
    connected
    |> Enum.map(& &1.node)
    |> Enum.uniq()
    |> Enum.reject(&Map.has_key?(apps, &1))
    |> Task.async_stream(fn node -> {node, Apps.running(node)} end,
      timeout: 10_000,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.reduce(%{}, fn
      {:ok, {node, {:ok, running}}}, acc ->
        Plugins.put_apps(plugins, node, running)
        Map.put(acc, node, running)

      {:ok, {node, _error}}, acc ->
        Plugins.put_apps(plugins, node, [])
        Map.put(acc, node, [])

      {:exit, {node, _reason}}, acc ->
        Plugins.put_apps(plugins, node, [])
        Map.put(acc, node, [])
    end)
  end

  @doc """
  The version of application `app` running on the attached node, such as
  `{:ok, "0.11.1"}`. Returns `:not_running` when it isn't running there, or
  when no node is attached. Library applications count, as they do for the
  Plugins menu.
  """
  @spec app_version(atom(), GenServer.server()) :: {:ok, String.t()} | :not_running
  def app_version(app, target \\ Target) when is_atom(app) do
    with node when node != nil <- __current_node__(target),
         {:ok, running} <- Apps.running(node),
         {_, vsn} <- List.keyfind(running, app, 0) do
      {:ok, vsn}
    else
      _ -> :not_running
    end
  end

  # The attached node, or nil: also when `target` isn't running (:noproc)
  # or doesn't answer in time (busy in a long kubectl connect).
  @doc false
  @spec __current_node__(GenServer.server()) :: node() | nil
  def __current_node__(target) do
    case Target.status(target) do
      %{status: :connected, node: node} -> node
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  The path of beamdash's details page for `pid`, a process on the attached
  node, to link to it: `<.link navigate={Beamdash.Plugin.process_path(pid)}>`.
  """
  @spec process_path(pid()) :: String.t()
  def process_path(pid) when is_pid(pid),
    do: "/processes?pid=" <> URI.encode_www_form(Beamdash.Format.pid(pid, :erlang))

  @doc """
  A link that moves beamdash's connection to `node`, a node the attached
  node is connected to, as clicking it on the Nodes tab does. With
  `return_to` (a beamdash path, such as the page's own
  `"/plugins/my_plugin/overview"`), beamdash comes back there once
  connected; a switch that fails stays on the Nodes tab, which says why.
  `<.link navigate={Beamdash.Plugin.switch_path(node, path)}>`.
  """
  @spec switch_path(node(), String.t() | nil) :: String.t()
  def switch_path(node, return_to \\ nil) when is_atom(node) do
    query = [switch: Atom.to_string(node)] ++ if(return_to, do: [return: return_to], else: [])
    "/nodes?" <> URI.encode_query(query)
  end

  @doc """
  The plugin's saved value for `key`, or `default` when there is none.
  `plugin` is the plugin's app name (`:my_plugin`), which keeps each
  plugin's settings apart. Values survive beamdash restarts. Older
  beamdash builds lack it: check
  `function_exported?(Beamdash.Plugin, :get_setting, 3)` to support them.
  """
  @spec get_setting(atom(), String.t(), term()) :: term()
  def get_setting(plugin, key, default \\ nil) when is_atom(plugin) and is_binary(key),
    do: Beamdash.Settings.plugin_setting(plugin, key, default)

  @doc """
  Saves `value` for the plugin's `key` (see `get_setting/3`). `value` must
  be JSON data: a string, number, boolean, list or map with string keys.
  `nil` removes the key.
  """
  @spec put_setting(atom(), String.t(), term()) :: :ok
  def put_setting(plugin, key, value) when is_atom(plugin) and is_binary(key),
    do: Beamdash.Settings.put_plugin_setting(plugin, key, value)

  @doc """
  Saves a map of string keys to JSON values in one write, retaining other
  preferences. A nil value removes a key. Returns an error when saving is
  disabled or the settings file cannot be written.
  """
  @spec put_settings(atom(), map()) :: :ok | {:error, :unsaved}
  def put_settings(plugin, changes) when is_atom(plugin) and is_map(changes),
    do: Beamdash.Settings.put_plugin_settings(plugin, changes)

  @doc """
  Stores `rows` of `kind` for plugin `plugin` (its app name) in beamdash's
  event store. `kind` is a slug of the plugin's choosing (like a page
  slug). Each row is a map with:

    * `:data` (required): JSON data, at most #{div(@max_event_bytes, 1024)} KB encoded. Atoms,
      pids and tuples are stored as text.
    * `:key`: a string to filter on in `query/3` (a cluster, a node, a pid).
    * `:at`: unix ms; now by default.
    * `:node`: the node it is about; the attached node by default (`""`
      when none is).

  Returns `:ok`, `{:error, :disabled}` when the event store is off, or
  `{:error, message}` for a bad kind or row (then nothing is stored).
  `opts` takes `store:`, the `Beamdash.Store` server, for tests.
  """
  @spec record(atom(), String.t(), [map()], keyword()) ::
          :ok | {:error, :disabled | String.t()}
  def record(plugin, kind, rows, opts \\ [])
      when is_atom(plugin) and is_binary(kind) and is_list(rows) and is_list(opts) do
    with :ok <- valid_kind(kind),
         {:ok, rows} <- event_rows(rows) do
      store_call(opts, &Store.record_plugin(Atom.to_string(plugin), kind, rows, &1))
    end
  end

  @doc """
  Plugin `plugin`'s rows of `kind`, newest first, as `{:ok, [%{id, at, node,
  key, data}]}`; `data` comes back as JSON decodes it (string keys). Options:
  `:from` and `:to` (unix ms), `:key`, `:node`, `:limit` (default 100, at
  most #{@max_query_rows}) and `store:`. Returns `{:error, :disabled}` when the event
  store is off.
  """
  @spec query(atom(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, :disabled | String.t()}
  def query(plugin, kind, opts \\ [])
      when is_atom(plugin) and is_binary(kind) and is_list(opts) do
    with :ok <- valid_kind(kind) do
      filters =
        opts
        |> Keyword.take([:from, :to, :key, :node])
        |> Keyword.put(:limit, opts |> Keyword.get(:limit, 100) |> min(@max_query_rows))

      store_call(opts, fn store ->
        {:ok, Store.query_plugin(Atom.to_string(plugin), kind, filters, store)}
      end)
    end
  end

  defp valid_kind(kind) do
    if __valid_slug__?(kind),
      do: :ok,
      else: {:error, "invalid kind #{inspect(kind)}: a kind is a slug, like \"handoffs\""}
  end

  defp event_rows(rows) do
    now = System.system_time(:millisecond)
    attached = Atom.to_string(__current_node__(Target) || :"")

    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case event_row(row, now, attached) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp event_row(%{data: data} = row, now, attached) do
    at = Map.get(row, :at, now)
    key = Map.get(row, :key)
    node = Map.get(row, :node) || attached

    cond do
      not is_integer(at) ->
        {:error, "a row's :at must be unix ms (an integer), got: #{inspect(at)}"}

      not (is_nil(key) or is_binary(key)) ->
        {:error, "a row's :key must be a string, got: #{inspect(key)}"}

      not (is_atom(node) or is_binary(node)) ->
        {:error, "a row's :node must be a node or a string, got: #{inspect(node)}"}

      byte_size(Jason.encode!(Store.jsonable(data))) > @max_event_bytes ->
        {:error, "a row's :data is over #{div(@max_event_bytes, 1024)} KB as JSON"}

      true ->
        {:ok, %{at: at, key: key, node: node, data: data}}
    end
  end

  defp event_row(row, _now, _attached),
    do: {:error, "a row must be a map with :data, got: #{inspect(row, limit: 5)}"}

  defp store_call(opts, fun) do
    store = Keyword.get(opts, :store, Store)
    if GenServer.whereis(store), do: fun.(store), else: {:error, :disabled}
  catch
    :exit, {:noproc, _} -> {:error, :disabled}
  end

  @doc "Whether beamdash's event store is on, so `record/4` and `query/3` work."
  @spec history?(keyword()) :: boolean()
  def history?(opts \\ []), do: GenServer.whereis(Keyword.get(opts, :store, Store)) != nil

  @doc "beamdash's own version, such as `\"0.1.0\"`."
  @spec version() :: String.t()
  def version, do: to_string(Application.spec(:beamdash, :vsn))

  @doc false
  # Whether `slug` is a valid page slug. Also used by the install's check of
  # a compiled `__beamdash_plugin__/0`.
  @spec __valid_slug__?(term()) :: boolean()
  def __valid_slug__?(slug), do: is_binary(slug) and Regex.match?(slug_regex(), slug)

  # Not a module attribute: a compiled regex can't be escaped into code on
  # OTP 28 with Elixir < 1.19.
  defp slug_regex, do: ~r/\A[a-z][a-z0-9_-]{0,31}\z/

  ## Option checks (compile time)

  defp declaration!(opts, env) do
    fail = fn message ->
      raise ArgumentError, "use Beamdash.Plugin in #{inspect(env.module)}: #{message}"
    end

    unless is_list(opts) and Enum.all?(opts, &match?({key, _} when is_atom(key), &1)) do
      fail.("expected a keyword list with :name and :pages, got: #{Macro.to_string(opts)}")
    end

    keys = Keyword.keys(opts)

    case keys -- @options do
      [] ->
        :ok

      [key | _] when key in [:apps, :beamdash, :versions] ->
        fail.(
          "unknown option #{inspect(key)}. The supported options are #{@options_text}. " <>
            "Supported applications, and the beamdash version, go in mix.exs as " <>
            "`runtime: false` deps, for example {:riak_core, \"~> 0.10\", runtime: false}"
        )

      [key | _] ->
        fail.("unknown option #{inspect(key)}. The supported options are #{@options_text}")
    end

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [key | _] -> fail.("option #{inspect(key)} is given more than once")
    end

    for key <- @required, not Keyword.has_key?(opts, key), do: fail.("missing #{inspect(key)}")

    name = Keyword.fetch!(opts, :name)

    unless is_binary(name) and name != "" do
      fail.(":name must be a non-empty string, got: #{Macro.to_string(name)}")
    end

    pages = pages!(Keyword.fetch!(opts, :pages), env, fail)

    %{
      name: name,
      pages: pages,
      main: main!(Keyword.get(opts, :main), pages, fail),
      mcp_tools: mcp_tools!(Keyword.get(opts, :mcp_tools, []), env, fail),
      collectors: collectors!(Keyword.get(opts, :collectors, []), env, fail),
      bench_drivers: bench_drivers!(Keyword.get(opts, :bench_drivers, []), env, fail)
    }
  end

  defp main!(nil, [first | _], _fail), do: first.slug

  defp main!(slug, pages, fail) do
    unless Enum.any?(pages, &(&1.slug == slug)) do
      fail.(
        ":main must be the slug of one of the pages (" <>
          Enum.map_join(pages, ", ", &inspect(&1.slug)) <> "), got: #{Macro.to_string(slug)}"
      )
    end

    slug
  end

  @doc """
  The main page of `plugin`, a declaration from `__beamdash_plugin__/0`:
  the page `main` names, or the first page (a plugin built before `main`
  existed has none).
  """
  @spec main_page(map()) :: map()
  def main_page(%{pages: [first | _] = pages} = plugin),
    do: Enum.find(pages, first, &(&1.slug == Map.get(plugin, :main)))

  defp pages!(pages, env, fail) do
    unless is_list(pages) and pages != [] do
      fail.(
        ":pages must be a non-empty list of {slug, label, module}, got: #{Macro.to_string(pages)}"
      )
    end

    pages = Enum.map(pages, &page!(&1, env, fail))

    pages
    |> Enum.map(& &1.slug)
    |> Enum.reduce(MapSet.new(), fn slug, seen ->
      if MapSet.member?(seen, slug), do: fail.("duplicate slug #{inspect(slug)} in :pages")
      MapSet.put(seen, slug)
    end)

    pages
  end

  defp page!({:{}, _, [slug, label, module]} = page, env, fail) do
    unless __valid_slug__?(slug) do
      fail.(
        "invalid slug #{Macro.to_string(slug)} in :pages. " <>
          "A slug is a string matching #{inspect(Regex.source(slug_regex()))}"
      )
    end

    unless is_binary(label) do
      fail.("the label of page #{inspect(slug)} must be a string, got: #{Macro.to_string(label)}")
    end

    case Macro.expand(module, env) do
      mod when is_atom(mod) and mod not in [nil, true, false] ->
        %{slug: slug, label: label, module: mod}

      _ ->
        fail.(
          "the module of page #{inspect(slug)} must be a module name (an alias or an atom), " <>
            "got: #{Macro.to_string(module)} in #{Macro.to_string(page)}"
        )
    end
  end

  defp page!(other, _env, fail) do
    fail.(":pages must be a list of {slug, label, module} tuples, got: #{Macro.to_string(other)}")
  end

  defp mcp_tools!(tools, env, fail) do
    unless is_list(tools) do
      fail.(
        ":mcp_tools must be a list of {name, description, input_schema, {module, fun}}, " <>
          "got: #{Macro.to_string(tools)}"
      )
    end

    tools = Enum.map(tools, &mcp_tool!(&1, env, fail))

    tools
    |> Enum.map(& &1.name)
    |> Enum.reduce(MapSet.new(), fn name, seen ->
      if MapSet.member?(seen, name),
        do: fail.("duplicate MCP tool #{inspect(name)} in :mcp_tools")

      MapSet.put(seen, name)
    end)

    tools
  end

  defp mcp_tool!(
         {:{}, _, [name_ast, description_ast, schema_ast, {module_ast, fun}]} = tool,
         env,
         fail
       ) do
    {name, _} = Code.eval_quoted(name_ast, [], env)
    {description, _} = Code.eval_quoted(description_ast, [], env)
    {schema, _} = Code.eval_quoted(schema_ast, [], env)
    module = Macro.expand(module_ast, env)

    unless __valid_slug__?(name) do
      fail.(
        "invalid MCP tool name #{inspect(name)} in :mcp_tools. A name is a slug, like \"ring\""
      )
    end

    unless is_binary(description) do
      fail.("the description of MCP tool #{inspect(name)} must be a string")
    end

    unless is_map(schema) do
      fail.("the input schema of MCP tool #{inspect(name)} must be a map")
    end

    unless is_atom(module) and module not in [nil, true, false] and is_atom(fun) and
             nested_under?(module, env.module) do
      fail.(
        "the call of MCP tool #{inspect(name)} must be {module, fun}, with a module that is " <>
          "#{inspect(env.module)} or nested under it, got: #{Macro.to_string(tool)}"
      )
    end

    %{name: name, description: description, input_schema: schema, call: {module, fun}}
  end

  defp mcp_tool!(other, _env, fail) do
    fail.(
      ":mcp_tools must be a list of {name, description, input_schema, {module, fun}} tuples, " <>
        "got: #{Macro.to_string(other)}"
    )
  end

  # The options are AST here, so names and modules are evaluated and expanded
  # the same way the MCP tools' are.
  defp bench_drivers!(drivers, env, fail) do
    unless is_list(drivers) do
      fail.(
        ":bench_drivers must be a list of {name, driver_module}, got: #{Macro.to_string(drivers)}"
      )
    end

    drivers = Enum.map(drivers, &bench_driver!(&1, env, fail))

    names = Enum.map(drivers, &elem(&1, 0))

    if length(Enum.uniq(names)) != length(names),
      do: fail.("duplicate bench driver name in :bench_drivers")

    drivers
  end

  defp bench_driver!({name_ast, module_ast} = driver, env, fail) do
    {name, _} = Code.eval_quoted(name_ast, [], env)
    module = Macro.expand(module_ast, env)

    unless is_binary(name) and is_atom(module) and module not in [nil, true, false] do
      fail.(
        ":bench_drivers must be a list of {name, driver_module}, got: #{Macro.to_string(driver)}"
      )
    end

    unless name != "" and String.length(name) <= 60 and String.trim(name) == name do
      fail.(
        "a bench driver name is 1 to 60 characters, without leading or trailing spaces, got: #{inspect(name)}"
      )
    end

    unless nested_under?(module, env.module) do
      fail.(
        "the driver of bench driver #{inspect(name)} must be a module that is " <>
          "#{inspect(env.module)} or nested under it, got: #{Macro.to_string(driver)}"
      )
    end

    {name, module}
  end

  defp bench_driver!(other, _env, fail) do
    fail.(
      ":bench_drivers must be a list of {name, driver_module}, got: #{Macro.to_string(other)}"
    )
  end

  defp collectors!(collectors, env, fail) do
    unless is_list(collectors) do
      fail.(
        ":collectors must be a list of {name, interval_ms, {module, fun}}, " <>
          "got: #{Macro.to_string(collectors)}"
      )
    end

    collectors = Enum.map(collectors, &collector!(&1, env, fail))

    collectors
    |> Enum.map(& &1.name)
    |> Enum.reduce(MapSet.new(), fn name, seen ->
      if MapSet.member?(seen, name),
        do: fail.("duplicate collector #{inspect(name)} in :collectors")

      MapSet.put(seen, name)
    end)

    collectors
  end

  defp collector!({:{}, _, [name, interval, {module_ast, fun}]} = collector, env, fail) do
    module = Macro.expand(module_ast, env)

    unless __valid_slug__?(name) do
      fail.(
        "invalid collector name #{Macro.to_string(name)} in :collectors. " <>
          "A name is a slug, like \"handoffs\""
      )
    end

    unless is_integer(interval) and interval >= @min_collector_ms do
      fail.(
        "the interval of collector #{inspect(name)} must be an integer of at least " <>
          "#{@min_collector_ms} ms, got: #{Macro.to_string(interval)}"
      )
    end

    unless is_atom(module) and module not in [nil, true, false] and is_atom(fun) and
             nested_under?(module, env.module) do
      fail.(
        "the call of collector #{inspect(name)} must be {module, fun}, with a module that is " <>
          "#{inspect(env.module)} or nested under it, got: #{Macro.to_string(collector)}"
      )
    end

    %{name: name, interval: interval, call: {module, fun}}
  end

  defp collector!(other, _env, fail) do
    fail.(
      ":collectors must be a list of {name, interval_ms, {module, fun}} tuples, " <>
        "got: #{Macro.to_string(other)}"
    )
  end

  @doc false
  # The shortest collector interval, also checked by the install.
  def __min_collector_ms__, do: @min_collector_ms

  defp nested_under?(module, entry) do
    name = Atom.to_string(module)
    base = Atom.to_string(entry)
    name == base or String.starts_with?(name, base <> ".")
  end
end
