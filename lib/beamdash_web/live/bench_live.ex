defmodule BeamdashWeb.BenchLive do
  @moduledoc """
  The Bench tab: a scenario of one or more steps run against the connected
  node. Each step is an RPC call, an HTTP request, a PostgreSQL query or a
  plugin driver, with its own workers, duration and rate. The steps run one
  after another (see `Beamdash.Bench.run_plan/2`). Inputs can be generators,
  drawn again for every call (see `Beamdash.Bench.Gen`).

  The run happens in a Task; the page shows the results when it ends, and its
  Run button is off until then. Each finished run is kept in the Store (when
  storing is on) and the last few are listed under the form.
  """
  use Phoenix.LiveView

  alias Beamdash.{Bench, ModuleCache, Store}
  alias BeamdashWeb.FunctionList

  @recent_runs 10
  @max_steps 20
  @max_name 60
  # the most scenarios the page lists: the Store keeps at most this many
  @listed_scenarios 1_000
  # the suggestions under an RPC step's module and function fields
  @pick_modules 20
  @pick_functions 30

  @impl true
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        running: false,
        run_ref: nil,
        run_mon: nil,
        result: nil,
        error: nil,
        recent: if(connected?(socket), do: recent_runs(), else: []),
        plugin_drivers: [],
        modules: [],
        steps: [blank_step()],
        tab: :configure,
        scenarios: if(connected?(socket), do: recent_scenarios(), else: []),
        loaded: nil
      )

    # read off the mount: asking the Plugins server can wait up to its call timeout
    # the loaded modules, for the RPC step's suggestions: the same list the Trace page uses
    socket =
      if connected?(socket) do
        socket
        |> start_async(:plugin_drivers, &plugin_drivers/0)
        |> start_async(:modules, &ModuleCache.modules/0)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("change", params, socket),
    do: {:noreply, assign(socket, steps: steps_from(params))}

  # the page's two tabs; any other value is ignored
  def handle_event("tab", %{"view" => "configure"}, socket),
    do: {:noreply, assign(socket, tab: :configure)}

  def handle_event("tab", %{"view" => "help"}, socket),
    do: {:noreply, assign(socket, tab: :help)}

  def handle_event("tab", _params, socket), do: {:noreply, socket}

  # A module suggestion under an RPC step: it must be one the node has loaded.
  def handle_event("pick_module", %{"index" => index, "mod" => name}, socket) do
    with {:ok, n} <- step_index(socket, index),
         {:ok, _mod} <- find_module(socket.assigns.modules, name) do
      {:noreply, update_step(socket, n, %{"module" => name, "function" => ""})}
    else
      _ -> {:noreply, socket}
    end
  end

  # A function suggestion: it must be exported or local in the step's module.
  def handle_event("pick_function", %{"index" => index, "fun" => fun}, socket) do
    with {:ok, n} <- step_index(socket, index),
         {:ok, mod} <- find_module(socket.assigns.modules, step_module(socket, n)),
         true <-
           Enum.any?(FunctionList.functions_of(socket.assigns.modules, mod), fn {f, _a, exported?} ->
             exported? and Atom.to_string(f) == fun
           end) do
      {:noreply, update_step(socket, n, %{"function" => fun})}
    else
      _ -> {:noreply, socket}
    end
  end

  # Saves the steps as they are on the form. A blank name gets an automatic one.
  def handle_event("save_scenario", params, socket) do
    name = params |> Map.get("name", "") |> to_string() |> String.trim()
    now = System.os_time(:millisecond)
    name = if name == "", do: "Scenario #{format_at(now)}", else: name

    cond do
      String.length(name) > @max_name ->
        {:noreply, assign(socket, error: "A scenario name is at most #{@max_name} characters.")}

      not storing?() ->
        {:noreply, assign(socket, error: "Storing is off, so the scenario was not saved.")}

      true ->
        steps =
          socket.assigns.steps
          |> Enum.with_index()
          |> Map.new(fn {step, i} -> {Integer.to_string(i), step} end)

        Store.record(:bench_scenarios, [
          %{at: now, node: to_string(node()), data: %{name: name, steps: steps}}
        ])

        {:noreply, assign(socket, scenarios: recent_scenarios(), error: nil, loaded: nil)}
    end
  end

  # Only a scenario the page listed can be loaded, so the id is checked against it.
  def handle_event("load_scenario", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.scenarios, &(to_string(&1.id) == to_string(id))) do
      nil ->
        {:noreply, assign(socket, error: "That scenario is not in the list.")}

      scenario ->
        steps = steps_from(%{"steps" => scenario.data["steps"]})

        {:noreply,
         assign(socket,
           steps: steps,
           loaded: scenario.data["name"],
           error: nil,
           tab: :configure
         )}
    end
  end

  def handle_event("add_step", _params, socket) do
    steps = socket.assigns.steps

    if length(steps) >= @max_steps do
      {:noreply, assign(socket, error: "A scenario has at most #{@max_steps} steps.")}
    else
      {:noreply, assign(socket, steps: steps ++ [blank_step()], error: nil)}
    end
  end

  def handle_event("remove_step", %{"index" => index}, socket) do
    steps = socket.assigns.steps

    case Integer.parse(to_string(index)) do
      {i, ""} when length(steps) > 1 and i >= 0 and i < length(steps) ->
        {:noreply, assign(socket, steps: List.delete_at(steps, i))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("run", _params, %{assigns: %{running: true}} = socket),
    do: {:noreply, socket}

  def handle_event("run", _params, %{assigns: %{conn: %{status: status}}} = socket)
      when status != :connected,
      do: {:noreply, assign(socket, error: "Connect to a node first.")}

  def handle_event("run", params, socket) do
    socket = assign(socket, steps: steps_from(params))

    case Bench.from_plan(
           Map.get(params, "steps"),
           socket.assigns.conn.node,
           socket.assigns.plugin_drivers
         ) do
      {:error, message} ->
        {:noreply, assign(socket, error: message, result: nil)}

      {:ok, phases} ->
        pid = self()
        ref = make_ref()
        node = socket.assigns.conn.node

        # Monitored, not linked: a crash in the run must not take the page down,
        # and the :DOWN message clears the busy state even if no result comes.
        {_task, mon} =
          spawn_monitor(fn ->
            send(pid, {:beamdash_bench_done, ref, run(phases, pid, node)})
          end)

        {:noreply,
         assign(socket, running: true, run_ref: ref, run_mon: mon, result: nil, error: nil)}
    end
  end

  @impl true
  def handle_async(:plugin_drivers, {:ok, drivers}, socket),
    do: {:noreply, assign(socket, plugin_drivers: drivers)}

  def handle_async(:plugin_drivers, {:exit, _reason}, socket),
    do: {:noreply, socket}

  def handle_async(:modules, {:ok, {:ok, modules}}, socket),
    do: {:noreply, assign(socket, modules: modules)}

  def handle_async(:modules, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, error: "Could not load the module list: #{inspect(reason)}")}

  def handle_async(:modules, {:exit, _reason}, socket),
    do: {:noreply, socket}

  @impl true
  def handle_info({:beamdash_bench_done, ref, outcome}, %{assigns: %{run_ref: ref}} = socket) do
    Process.demonitor(socket.assigns.run_mon, [:flush])

    socket =
      case outcome do
        {:ok, result} ->
          save_run(result)
          assign(socket, result: result, error: nil, recent: recent_runs())

        {:error, message} ->
          assign(socket, result: nil, error: message)
      end

    {:noreply, finish(socket)}
  end

  def handle_info({:beamdash_bench_done, _stale, _outcome}, socket),
    do: {:noreply, socket}

  # The run's process ended without sending a result (it crashed or was killed).
  def handle_info({:DOWN, mon, :process, _pid, reason}, %{assigns: %{run_mon: mon}} = socket) do
    {:noreply,
     socket
     |> assign(result: nil, error: "The run stopped: #{Exception.format_exit(reason)}")
     |> finish()}
  end

  def handle_info({:DOWN, _mon, :process, _pid, _reason}, socket), do: {:noreply, socket}

  defp finish(socket), do: assign(socket, running: false, run_ref: nil, run_mon: nil)

  # A crash in a driver is already counted as an error per call. This catches
  # what escapes the runner, of any kind, so Run is never left disabled.
  defp run(phases, owner, node) do
    {:ok, Map.put(Bench.run_plan(phases, owner: owner), :node, node)}
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end

  # The bench drivers of the active plugins, as `[{"app/name", module}]`.
  # Named by app, so two plugins that declare one name stay apart.
  defp plugin_drivers do
    if Process.whereis(Beamdash.Plugins) do
      for plugin <- Beamdash.Plugins.active(),
          {name, module} <- plugin.bench_drivers,
          do: {"#{plugin.app}/#{name}", module}
    else
      []
    end
  catch
    :exit, _ -> []
  end

  # The run is kept as a summary: the numbers per phase, not every sample.
  defp save_run(%{node: node} = result) do
    if Process.whereis(Store) do
      row = %{
        at: System.os_time(:millisecond),
        node: to_string(node),
        data: %{
          elapsed_ms: result.elapsed_ms,
          phases:
            Enum.map(result.phases, fn phase ->
              %{
                label: phase.label,
                workers: phase.concurrency,
                rate: phase.rate,
                duration_ms: phase.duration_ms,
                ok: phase.step.ok,
                errors: phase.step.errors,
                p99_us: phase.step.p99_us
              }
            end)
        }
      }

      Store.record(:bench, [row])
    end

    :ok
  end

  defp recent_runs do
    if Process.whereis(Store), do: Store.query(:bench, limit: @recent_runs), else: []
  end

  defp recent_scenarios do
    if storing?(), do: Store.query(:bench_scenarios, limit: @listed_scenarios), else: []
  end

  defp storing?, do: Process.whereis(Store) != nil

  ## The step list, as typed. Entries are string-keyed maps, one per step.

  @step_fields ~w(type label concurrency duration rate module function args method url body
                  expect query params driver plugin_args)

  ## The RPC step's module and function suggestions (as the Trace page lists them)

  defp step_index(socket, index) do
    case Integer.parse(to_string(index)) do
      {n, ""} when n >= 0 and n < length(socket.assigns.steps) -> {:ok, n}
      _ -> :error
    end
  end

  defp update_step(socket, n, changes),
    do: assign(socket, steps: List.update_at(socket.assigns.steps, n, &Map.merge(&1, changes)))

  defp step_module(socket, n), do: socket.assigns.steps |> Enum.at(n) |> Map.get("module")

  # The form writes an Elixir module without its prefix ("Enum", for Elixir.Enum), and
  # writes a name with a capital as an Elixir module. So only the modules the form can
  # write back to the same module are offered: Elixir modules, and Erlang ones whose
  # names do not start with a capital.
  defp suggestable?(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> rest -> capital?(rest)
      name -> not capital?(name)
    end
  end

  defp capital?(<<c, _::binary>>), do: c in ?A..?Z
  defp capital?(_), do: false

  defp module_name(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> rest -> rest
      name -> name
    end
  end

  # The loaded module the form's text names, if it can be offered.
  defp find_module(modules, name) do
    name = String.trim(to_string(name || ""))

    Enum.find_value(modules, :error, fn {mod, _exports, _locals} ->
      if suggestable?(mod) and module_name(mod) == name, do: {:ok, mod}
    end)
  end

  # Modules whose name holds what is typed, at most @pick_modules; nothing until something is typed.
  defp pick_modules(modules, typed, syntax) do
    if String.trim(typed || "") == "" do
      []
    else
      modules
      |> Enum.filter(fn {mod, _, _} -> suggestable?(mod) end)
      |> FunctionList.matching_modules(typed, syntax)
      |> Enum.take(@pick_modules)
    end
  end

  # The step's module's exported functions, filtered by the function field, at most
  # @pick_functions. Local functions are left out: an RPC call reaches exports only.
  defp pick_functions(modules, step, syntax) do
    case find_module(modules, step["module"]) do
      {:ok, mod} ->
        needle = FunctionList.needle(step["function"] || "")

        modules
        |> FunctionList.functions_of(mod)
        |> Enum.filter(fn {_fun, _arity, exported?} -> exported? end)
        |> Enum.filter(&FunctionList.matches?(&1, needle, syntax))
        |> Enum.take(@pick_functions)

      :error ->
        []
    end
  end

  # What one RPC step's suggestions show, computed once per render.
  defp picks(modules, step, syntax) do
    %{
      modules: pick_modules(modules, step["module"], syntax),
      loaded?: match?({:ok, _}, find_module(modules, step["module"])),
      functions: pick_functions(modules, step, syntax)
    }
  end

  defp blank_step do
    Map.new(@step_fields, fn
      "type" -> {"type", "rpc"}
      "concurrency" -> {"concurrency", "4"}
      "duration" -> {"duration", "10"}
      "method" -> {"method", "get"}
      field -> {field, ""}
    end)
  end

  # Phoenix sends the steps as a map of index to entry, with other form fields beside it.
  defp steps_from(params) do
    case Map.get(params, "steps") do
      steps when is_map(steps) ->
        # a client can send anything: only map entries are steps, and at most @max_steps are shown
        entries =
          steps
          |> Enum.sort_by(fn {key, _} -> index(key) end)
          |> Enum.map(fn {_key, entry} -> entry end)
          |> Enum.filter(&is_map/1)
          |> Enum.take(@max_steps)
          |> Enum.map(&Map.merge(blank_step(), &1))

        if entries == [], do: [blank_step()], else: entries

      _ ->
        [blank_step()]
    end
  end

  defp index(key) do
    case Integer.parse(to_string(key)) do
      {n, ""} -> n
      _ -> 0
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :picks,
        Map.new(Enum.with_index(assigns.steps), fn {step, i} ->
          {i, picks(assigns.modules, step, assigns.syntax)}
        end)
      )

    ~H"""
    <main class="wrap bench-page">
      <BeamdashWeb.Layouts.header
        active={:bench}
        syntax={@syntax}
        conn={assigns[:conn]}
        ask={assigns[:ask]}
        ask_on={BeamdashWeb.JevSection.ask_on?(assigns[:jev_enabled])}
      />

      <h1>Bench</h1>
      <p class="muted small">
        Sends load to the connected node. Each step runs with its own workers, duration and rate,
        one after another. Keep the numbers low on a system that serves real traffic.
      </p>

      <nav class="seg bench-tabs" role="tablist" aria-label="Bench view">
        <button
          :for={{view, label} <- [configure: "Configure", help: "Help"]}
          type="button"
          role="tab"
          aria-selected={to_string(@tab == view)}
          class={["seg-btn", @tab == view && "active"]}
          phx-click="tab"
          phx-value-view={view}
        >
          {label}
        </button>
      </nav>

      <section
        :if={@tab == :configure}
        id="bench-scenarios"
        class="bench-scenarios"
        aria-label="Saved scenarios"
      >
        <h2>Scenarios</h2>
        <form id="bench-save" phx-submit="save_scenario" class="bench-save">
          <label>
            Name
            <input
              type="text"
              name="name"
              maxlength="60"
              placeholder="Leave blank for an automatic name"
            />
          </label>
          <button type="submit" disabled={!storing?()}>Save scenario</button>
        </form>
        <p :if={!storing?()} class="muted small">
          Storing is off, so scenarios cannot be saved or loaded.
        </p>
        <p :if={@loaded} class="muted small" role="status">Loaded “{@loaded}”.</p>

        <p :if={storing?() and @scenarios == []} class="muted small">
          No saved scenarios yet. Set up the steps below and save them with a name.
        </p>
        <table :if={@scenarios != []} class="bench-results">
          <thead>
            <tr>
              <th>Name</th>
              <th>Saved</th>
              <th>Steps</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={scenario <- @scenarios}>
              <td>{scenario.data["name"]}</td>
              <td>{format_at(scenario.at)}</td>
              <td>{map_size(scenario.data["steps"] || %{})}</td>
              <td>
                <button
                  type="button"
                  class="small-btn secondary"
                  phx-click="load_scenario"
                  phx-value-id={scenario.id}
                  aria-label={"Load scenario #{scenario.data["name"]}"}
                >
                  Load
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </section>

      <form
        :if={@tab == :configure}
        id="bench-form"
        role="tabpanel"
        phx-change="change"
        phx-submit="run"
        class="bench-form"
      >
        <fieldset
          :for={{step, i} <- Enum.with_index(@steps)}
          class="bench-step"
          id={"bench-step-#{i}"}
        >
          <legend>Step {i + 1}</legend>

          <div class="bench-opts">
            <label>
              Type
              <select name={"steps[#{i}][type]"}>
                <option value="rpc" selected={step["type"] == "rpc"}>RPC (on the node)</option>
                <option value="http" selected={step["type"] == "http"}>HTTP request</option>
                <option value="sql" selected={step["type"] == "sql"}>PostgreSQL query</option>
                <option value="plugin" selected={step["type"] == "plugin"}>Plugin driver</option>
              </select>
            </label>
            <label>
              Label (optional) <input type="text" name={"steps[#{i}][label]"} value={step["label"]} />
            </label>
            <label>
              Workers
              <input
                type="number"
                name={"steps[#{i}][concurrency]"}
                value={step["concurrency"]}
                min="1"
                max="50"
                required
              />
            </label>
            <label>
              Duration (seconds)
              <input
                type="number"
                name={"steps[#{i}][duration]"}
                value={step["duration"]}
                min="1"
                max="60"
                required
              />
            </label>
            <label>
              Rate (passes/s, blank = as fast as possible)
              <input
                type="number"
                name={"steps[#{i}][rate]"}
                value={step["rate"]}
                placeholder="closed loop"
                min="1"
                max="10000"
              />
            </label>
          </div>

          <div :if={step["type"] == "rpc"} class="bench-opts">
            <label>
              Module
              <input
                type="text"
                name={"steps[#{i}][module]"}
                value={step["module"]}
                placeholder="erlang"
                maxlength="255"
              />
            </label>
            <div :if={@picks[i].modules != []} class="bench-pick">
              <span class="muted small">Loaded modules</span>
              <ul class="modules">
                <li :for={mod <- @picks[i].modules}>
                  <button
                    type="button"
                    class="small-btn secondary"
                    phx-click="pick_module"
                    phx-value-index={i}
                    phx-value-mod={module_name(mod)}
                  >
                    {module_name(mod)}
                  </button>
                </li>
              </ul>
            </div>
            <label>
              Function
              <input
                type="text"
                name={"steps[#{i}][function]"}
                value={step["function"]}
                placeholder="statistics"
              />
            </label>
            <div :if={@picks[i].loaded?} class="bench-pick">
              <span class="muted small">Exported functions of {step["module"]}</span>
              <ul class="modules">
                <li :for={{fun, arity, _exported} <- @picks[i].functions}>
                  <button
                    type="button"
                    class="small-btn secondary"
                    phx-click="pick_function"
                    phx-value-index={i}
                    phx-value-fun={Atom.to_string(fun)}
                  >
                    {Atom.to_string(fun)}/{arity}
                  </button>
                </li>
              </ul>
            </div>
            <label>
              Arguments (JSON list; strings arrive as binaries)
              <input type="text" name={"steps[#{i}][args]"} value={step["args"]} placeholder="[]" />
            </label>
          </div>

          <div :if={step["type"] == "http"} class="bench-opts">
            <label>
              Method
              <select name={"steps[#{i}][method]"}>
                <option
                  :for={m <- ~w(get head post put patch delete)}
                  value={m}
                  selected={step["method"] == m}
                >
                  {String.upcase(m)}
                </option>
              </select>
            </label>
            <label>
              URL
              <input
                type="url"
                name={"steps[#{i}][url]"}
                value={step["url"]}
                placeholder="http://127.0.0.1:4000/health"
              />
            </label>
            <label>
              Body (POST, PUT, PATCH; JSON may hold generators)
              <input type="text" name={"steps[#{i}][body]"} value={step["body"]} />
            </label>
            <label>
              Expected status
              <input
                type="text"
                name={"steps[#{i}][expect]"}
                value={step["expect"]}
                placeholder="200 (empty: any 2xx)"
              />
            </label>
          </div>

          <div :if={step["type"] == "sql"} class="bench-opts">
            <label>
              URL
              <input
                type="text"
                name={"steps[#{i}][url]"}
                value={step["url"]}
                placeholder="postgres://user:password@host:5432/db"
              />
            </label>
            <label>
              Query
              <input
                type="text"
                name={"steps[#{i}][query]"}
                value={step["query"]}
                placeholder="select $1::int"
              />
            </label>
            <label>
              Parameters (JSON list, for $1, $2, ...; may hold generators)
              <input type="text" name={"steps[#{i}][params]"} value={step["params"]} placeholder="[]" />
            </label>
            <p class="muted small">Runs against the database itself: point it at one you can load.</p>
          </div>

          <div :if={step["type"] == "plugin"} class="bench-opts">
            <p :if={@plugin_drivers == []} class="muted small">
              No active plugin provides a bench driver.
            </p>
            <label :if={@plugin_drivers != []}>
              Driver
              <select name={"steps[#{i}][driver]"}>
                <option value="">Pick a driver</option>
                <option
                  :for={{name, _module} <- @plugin_drivers}
                  value={name}
                  selected={step["driver"] == name}
                >
                  {name}
                </option>
              </select>
            </label>
            <label>
              Arguments (JSON object; may hold generators)
              <input
                type="text"
                name={"steps[#{i}][plugin_args]"}
                value={step["plugin_args"]}
                placeholder="{}"
              />
            </label>
          </div>

          <button
            type="button"
            phx-click="remove_step"
            phx-value-index={i}
            disabled={length(@steps) == 1}
            aria-label={"Remove step #{i + 1}"}
            class="small-btn secondary"
          >
            Remove step
          </button>
        </fieldset>

        <div class="bench-actions">
          <button
            type="button"
            phx-click="add_step"
            disabled={length(@steps) >= 20}
            class="small-btn secondary"
          >
            Add step
          </button>
          <button type="submit" id="bench-run" disabled={@running or @conn.status != :connected}>
            {if @running, do: "Running…", else: "Run scenario"}
          </button>
        </div>
      </form>

      <section
        :if={@tab == :help}
        id="bench-help"
        role="tabpanel"
        aria-label="How to use the Bench page"
        class="bench-help"
        phx-no-curly-interpolation
      >
        <h2>How to run a scenario</h2>
        <ol>
          <li>Connect to a node first. The Run button stays off until the connection is up.</li>
          <li>On the Configure tab, add a step for each thing to measure and pick its type.</li>
          <li>
            Set each step's concurrency (workers), duration and rate. The steps run one after
            another, in the order shown.
          </li>
          <li>Press Run scenario. The results appear below the tabs when the run ends.</li>
        </ol>
        <p>
          Each finished run is kept, and the last few are listed under Recent runs. A scenario
          holds up to 20 steps.
        </p>

        <h2>Step types</h2>
        <dl>
          <dt>RPC (on the node)</dt>
          <dd>
            Calls a function on the connected node. Module and function are names such as
            <code>erlang</code>
            and <code>statistics</code>. Arguments are a JSON list, for
            example <code>[":run_queue"]</code>. Typing a module lists the modules the node has
            loaded that match; pick one to fill the field. Once the module is loaded, its
            functions are listed under the function field, and a click fills it in.
          </dd>
          <dt>HTTP request</dt>
          <dd>
            Sends a request to an http(s) URL. Pick the method. A body (JSON or text) goes with
            POST, PUT and PATCH. A call is ok when the status is the expected one (2xx by default).
            Redirects are not followed.
          </dd>
          <dt>PostgreSQL query</dt>
          <dd>
            Runs SQL on a <code>postgres://</code>
            URL. Use <code>$1</code>, <code>$2</code>
            for values and give them as a JSON list of parameters. The label shows the start of
            the query, never the URL, because the URL holds the password.
          </dd>
          <dt>Plugin driver</dt>
          <dd>
            Runs a bench driver that an active plugin provides. Pick the driver and give its
            arguments as a JSON object. The page lists the drivers that are loaded.
          </dd>
        </dl>

        <h2>Concurrency, duration and rate</h2>
        <ul>
          <li>
            <strong>Concurrency</strong> is the number of workers, 1 to 50. Each worker makes calls
            one after another.
          </li>
          <li>
            <strong>Duration</strong> is how long the step runs, 1 to 60 seconds. A call still in
            progress when the time is up is finished before the step ends.
          </li>
          <li>
            <strong>Rate</strong> is optional. Blank means closed loop: each worker starts its next
            call as soon as the last one returns. A number is the target calls per second for the
            whole step, spread over the workers. When the node cannot keep up, the lag is added to
            the latency of the calls, so a slow node shows as slow calls.
          </li>
        </ul>

        <h2>Generators: values drawn again for every call</h2>
        <p>
          A generator stands in for a value and is drawn again on each call, the way generators
          work in property-based tests. It is not seeded, so two runs differ.
        </p>
        <p>In JSON (arguments, parameters, body), a generator is an object with one key:</p>
        <ul>
          <li><code>{"$int": [1, 100]}</code> an integer from 1 to 100, both ends included</li>
          <li><code>{"$float": [0.0, 1.0]}</code> a float in the range</li>
          <li><code>{"$bool": true}</code> true or false</li>
          <li><code>{"$uuid": true}</code> a random UUID</li>
          <li>
            <code>{"$string": 8}</code>
            8 random letters and digits; <code>[4, 12]</code>
            for a length range
          </li>
          <li><code>{"$choice": ["a", "b"]}</code> one of the listed values</li>
        </ul>
        <p>
          A generator can sit anywhere in a list or object, so
          <code>{"id": {"$int": [1, 9]}, "tag": {"$choice": ["x", "y"]}}</code>
          is a new object on every call.
        </p>
        <p>In the HTTP URL, write the inline form inside double braces:</p>
        <ul>
          <li><code>{{$int:1,9}}</code> an integer from 1 to 9</li>
          <li><code>{{$choice:a,b}}</code> one of the values, separated by commas</li>
          <li><code>{{$uuid}}</code> a random UUID</li>
          <li>
            <code>{{$string:8}}</code> or <code>{{$string:4,12}}</code> random letters and digits
          </li>
          <li><code>{{$float:0,1}}</code> and <code>{{$bool}}</code> also work</li>
        </ul>
        <p>
          A drawn value in the URL is percent-encoded, so it cannot change the path or the host.
          A misspelt placeholder is an error when the step is built, not a request that fails on
          every call.
        </p>

        <h2>Saving and loading scenarios</h2>
        <p>
          Save keeps the steps as they are on the form, with the name you give. A blank name
          gets an automatic one, with the date and time. Load, in the list on the Configure tab,
          puts a saved scenario's steps back on the form. A saved scenario is kept until it is
          purged by age (ten years) or by count (1,000 scenarios), and saving the same name twice
          keeps both.
        </p>

        <h2>Reading the results</h2>
        <dl>
          <dt>Workers and Rate</dt>
          <dd>The concurrency of the step and its target rate, or closed loop.</dd>
          <dt>OK and Errors</dt>
          <dd>Calls that succeeded and calls that failed, by the step's own rule.</dd>
          <dt>Calls/s</dt>
          <dd>Successful calls per second over the step's duration.</dd>
          <dt>p50, p99 and max</dt>
          <dd>
            How long calls took: the median, the 99th percentile and the slowest call, in
            milliseconds.
          </dd>
          <dt>Last error</dt>
          <dd>The most recent error of the step, so you can tell what is failing.</dd>
        </dl>

        <h2>Before you run</h2>
        <p>
          Keep the numbers low on a system that serves real traffic. An RPC step runs the function
          on the connected node itself, and HTTP and SQL steps send real requests to the URL you
          type.
        </p>
      </section>

      <p :if={@error} class="error" role="alert">{@error}</p>

      <table :if={@result} id="bench-results" class="bench-results">
        <caption class="muted small">
          {length(@result.phases)} step(s), {Float.round(@result.elapsed_ms / 1000, 1)} s in all
        </caption>
        <thead>
          <tr>
            <th>Step</th>
            <th>Workers</th>
            <th>Rate</th>
            <th>Duration</th>
            <th>OK</th>
            <th>Errors</th>
            <th>Calls/s</th>
            <th>p50 ms</th>
            <th>p99 ms</th>
            <th>max ms</th>
            <th>Last error</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={{phase, n} <- Enum.with_index(@result.phases, 1)}>
            <td>{n}. {phase.label}</td>
            <td>{phase.concurrency}</td>
            <td>{phase.rate || "closed loop"}</td>
            <td>{phase.duration_ms / 1000} s</td>
            <td>{phase.step.ok}</td>
            <td>{phase.step.errors}</td>
            <td>{phase.step.rps}</td>
            <td>{ms(phase.step.p50_us)}</td>
            <td>{ms(phase.step.p99_us)}</td>
            <td>{ms(phase.step.max_us)}</td>
            <td class="bench-error">{phase.step.last_error || "–"}</td>
          </tr>
        </tbody>
      </table>

      <section :if={@recent != []} id="bench-recent" aria-label="Recent runs">
        <h2>Recent runs</h2>
        <table class="bench-results">
          <thead>
            <tr>
              <th>When</th>
              <th>Node</th>
              <th>Steps</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={run <- @recent}>
              <td>{format_at(run.at)}</td>
              <td>{run.node}</td>
              <td>
                <div :for={p <- run.data["phases"] || []}>
                  {p["label"]}: {p["workers"]} workers, {p["rate"] || "closed loop"}, {p["ok"]} OK / {p[
                    "errors"
                  ]} errors, p99 {ms(p["p99_us"])} ms
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </section>
    </main>
    """
  end

  defp ms(nil), do: "–"
  defp ms(us), do: Float.round(us / 1000, 2)

  defp format_at(at) do
    at
    |> DateTime.from_unix!(:millisecond)
    |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
  end
end
