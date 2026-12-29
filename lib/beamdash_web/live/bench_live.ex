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

  alias Beamdash.{Bench, Connections, ModuleCache, Settings, Store, Target}
  alias Beamdash.Bench.Curl
  alias BeamdashWeb.FunctionList
  alias Phoenix.LiveView.JS

  @recent_runs 10
  @max_steps 20
  @max_name 60
  # the most scenarios the page lists: the Store keeps at most this many
  @listed_scenarios 1_000

  @impl true
  def mount(_params, session, socket) do
    server = session["server"]
    %{status: status, node: node} = Target.status(server)

    # A nested view: the router's on_mount hooks do not run here, so the time zone
    # is read and followed by this view itself.
    if connected?(socket) do
      Target.subscribe(server)
      Phoenix.PubSub.subscribe(Beamdash.PubSub, "settings")
    end

    socket =
      assign(socket,
        timezone: Settings.timezone(),
        server: server,
        status: status,
        node: node,
        running: false,
        progress: nil,
        run_ref: nil,
        run_mon: nil,
        result: nil,
        error: nil,
        recent: if(connected?(socket), do: recent_runs(), else: []),
        plugin_drivers: [],
        modules: [],
        steps: [blank_step()],
        editing: 0,
        run_detail: nil,
        tab: :configure,
        loaded: nil,
        scenario_name: ""
      )
      |> load_scenarios()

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
  def handle_event("change", params, socket) do
    old = socket.assigns.steps

    steps =
      old
      |> then(&reset_functions_of_changed_modules(&1, steps_from(params, old)))
      |> then(&clear_hidden_bodies(old, &1))

    {:noreply, assign(socket, steps: steps)}
  end

  # the page's two tabs; any other value is ignored
  def handle_event("tab", %{"view" => "configure"}, socket),
    do: {:noreply, assign(socket, tab: :configure)}

  def handle_event("tab", %{"view" => "help"}, socket),
    do: {:noreply, assign(socket, tab: :help)}

  def handle_event("tab", _params, socket), do: {:noreply, socket}

  # Saves the steps as they are on the form. A blank name gets an automatic one.
  def handle_event("save_scenario", params, socket) do
    name = params |> Map.get("name", "") |> to_string() |> String.trim()
    now = System.os_time(:millisecond)
    name = if name == "", do: "Scenario #{format_at(now, socket.assigns.timezone)}", else: name

    cond do
      String.length(name) > @max_name ->
        {:noreply, assign(socket, error: "A scenario name is at most #{@max_name} characters.")}

      not storing?() ->
        {:noreply, assign(socket, error: "Storing is off, so the scenario was not saved.")}

      true ->
        steps =
          socket.assigns.steps
          |> Enum.with_index()
          # the curl text is an import helper: the fields it set are what a scenario keeps
          |> Map.new(fn {step, i} -> {Integer.to_string(i), Map.delete(step, "curl")} end)

        # The name is the key. The rows with the name are read just before the save (so a save
        # from another tab is seen), and only those are removed, after the new row is recorded: a
        # failed save leaves the old rows in place.
        replaced = for old <- recent_scenarios(), old.data["name"] == name, do: old.id

        Store.record(:bench_scenarios, [
          %{at: now, node: to_string(node()), data: %{name: name, steps: steps}}
        ])

        for id <- replaced, do: Store.delete(:bench_scenarios, id)

        {:noreply,
         socket
         |> load_scenarios()
         |> assign(
           error: nil,
           # the saved scenario is open now, so its close icon shows
           loaded: name,
           scenario_name: Map.get(params, "name", "")
         )}
    end
  end

  # Only a scenario the page listed can be deleted, so the id is checked against the list
  def handle_event("delete_scenario", %{"id" => id}, socket) do
    case listed_id(socket, id) do
      :error ->
        {:noreply, assign(socket, error: "That scenario is not in the list.")}

      {:ok, scenario_id} ->
        Store.delete(:bench_scenarios, scenario_id)
        {:noreply, socket |> load_scenarios() |> assign(error: nil)}
    end
  end

  # Only a scenario the page listed can be loaded, so the id is checked against it.
  def handle_event("load_scenario", %{"id" => id}, socket) do
    with {:ok, scenario_id} <- listed_id(socket, id),
         %{} = scenario <- Enum.find(recent_scenarios(), &(&1.id == scenario_id)) do
      steps = steps_from(%{"steps" => scenario.data["steps"]})

      {:noreply,
       assign(socket,
         steps: steps,
         # loaded steps show as text; a step opens for editing only on Edit or Add step
         editing: nil,
         loaded: scenario.data["name"],
         scenario_name: scenario.data["name"] || "",
         error: nil,
         tab: :configure
       )}
    else
      # the list is read again, so a row another tab deleted goes from the page
      _ ->
        {:noreply,
         socket |> load_scenarios() |> assign(error: "That scenario is not in the list.")}
    end
  end

  # Closing a loaded or saved scenario starts a new one: a single blank step, open for editing,
  # and no name, so a later save does not replace the closed scenario.
  def handle_event("close_scenario", _params, socket) do
    {:noreply,
     assign(socket,
       steps: [blank_step()],
       editing: 0,
       loaded: nil,
       scenario_name: "",
       error: nil
     )}
  end

  def handle_event("add_step", _params, socket) do
    steps = socket.assigns.steps

    if length(steps) >= @max_steps do
      {:noreply, assign(socket, error: "A scenario has at most #{@max_steps} steps.")}
    else
      {:noreply,
       assign(socket, steps: steps ++ [blank_step()], editing: length(steps), error: nil)}
    end
  end

  # A row of the run history opens its details (the run must be one the page lists)
  def handle_event("show_run", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.recent, &(to_string(&1.id) == to_string(id))) do
      nil -> {:noreply, socket}
      run -> {:noreply, assign(socket, run_detail: run)}
    end
  end

  # A close with no run open (a second close event) changes nothing, so it adds no history entry
  def handle_event("close_run", _params, %{assigns: %{run_detail: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("close_run", _params, socket),
    do: {:noreply, assign(socket, run_detail: nil)}

  # Deletes a run the page lists; its details close if they are open on it
  def handle_event("delete_run", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.recent, &(to_string(&1.id) == to_string(id))) do
      nil ->
        {:noreply, socket}

      run ->
        if Process.whereis(Store), do: Store.delete(:bench, run.id)

        # deleting the open run closes it
        if socket.assigns.run_detail && socket.assigns.run_detail.id == run.id do
          {:noreply, assign(socket, recent: recent_runs(), run_detail: nil)}
        else
          {:noreply, assign(socket, recent: recent_runs())}
        end
    end
  end

  # Only one step is open for editing; the others show as text until their Edit button is used.
  def handle_event("edit_step", %{"index" => index}, socket) do
    case Integer.parse(to_string(index)) do
      {i, ""} when i >= 0 and i < length(socket.assigns.steps) ->
        {:noreply, assign(socket, editing: i)}

      _ ->
        {:noreply, socket}
    end
  end

  # Format JSON rewrites the step's body pretty-printed; a body that is not JSON is reported
  def handle_event("format_body", %{"index" => index}, socket) do
    case Integer.parse(to_string(index)) do
      {i, ""} when i >= 0 and i < length(socket.assigns.steps) ->
        step = Enum.at(socket.assigns.steps, i)

        case Jason.decode(String.trim(step["body"] || "")) do
          {:ok, term} ->
            pretty = Jason.encode!(term, pretty: true)
            steps = List.replace_at(socket.assigns.steps, i, Map.put(step, "body", pretty))
            {:noreply, assign(socket, steps: steps, error: nil)}

          {:error, _} ->
            {:noreply,
             assign(socket,
               error: "Step #{i + 1}: the body is not JSON, so it cannot be formatted."
             )}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Save closes the open step: its values already reached the page through the form's change events
  def handle_event("save_step", _params, socket),
    do: {:noreply, assign(socket, editing: nil)}

  # A header row is a map keyed by its position in the step. A new row takes the next key and a
  # removed row drops its key, so the other rows keep their keys.
  def handle_event("add_header", %{"index" => raw}, socket) do
    case step_index(raw, socket) do
      {:ok, i} ->
        steps =
          List.update_at(socket.assigns.steps, i, fn step ->
            headers = header_map(step)
            next = headers |> Map.keys() |> Enum.map(&index/1) |> Enum.max(fn -> -1 end)
            row = %{"name" => "", "value" => ""}
            Map.put(step, "headers", Map.put(headers, Integer.to_string(next + 1), row))
          end)

        {:noreply, assign(socket, steps: steps)}

      :error ->
        {:noreply, socket}
    end
  end

  # Import curl fills the step's method, URL, headers and body from the pasted command. The
  # command's fields replace the step's own; a command that cannot be read is reported.
  def handle_event("import_curl", %{"index" => raw}, socket) do
    case step_index(raw, socket) do
      {:ok, i} ->
        step = Enum.at(socket.assigns.steps, i)

        case Curl.to_step(step["curl"]) do
          {:ok, fields} ->
            # the imported request is shown in Context, where its body can be seen
            fields = Map.put(fields, "panel", "context")
            steps = List.replace_at(socket.assigns.steps, i, Map.merge(step, fields))
            {:noreply, assign(socket, steps: steps, error: nil)}

          {:error, message} ->
            {:noreply, assign(socket, error: "Step #{i + 1}: #{message}")}
        end

      :error ->
        {:noreply, socket}
    end
  end

  # The HTTP step's panel: Import curl or Context. It is kept on the step, and a form field
  # carries it, so the form's change events do not reset it.
  def handle_event("http_panel", %{"index" => raw, "panel" => panel}, socket)
      when panel in ["curl", "context"] do
    case step_index(raw, socket) do
      {:ok, i} ->
        steps = List.update_at(socket.assigns.steps, i, &Map.put(&1, "panel", panel))
        {:noreply, assign(socket, steps: steps)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("http_panel", _params, socket), do: {:noreply, socket}

  def handle_event("remove_header", %{"index" => raw, "row" => row}, socket)
      when is_binary(row) do
    case step_index(raw, socket) do
      {:ok, i} ->
        steps =
          List.update_at(socket.assigns.steps, i, fn step ->
            Map.put(step, "headers", Map.delete(header_map(step), row))
          end)

        {:noreply, assign(socket, steps: steps)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("remove_step", %{"index" => index}, socket) do
    steps = socket.assigns.steps

    case Integer.parse(to_string(index)) do
      {i, ""} when length(steps) > 1 and i >= 0 and i < length(steps) ->
        editing = after_removal(socket.assigns.editing, i, length(steps) - 1)
        {:noreply, assign(socket, steps: List.delete_at(steps, i), editing: editing)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("run", _params, %{assigns: %{running: true}} = socket),
    do: {:noreply, socket}

  def handle_event("run", _params, %{assigns: %{status: status}} = socket)
      when status != :connected,
      do: {:noreply, assign(socket, error: "Connect to a node first.")}

  def handle_event("run", params, socket) do
    steps = steps_from(params, socket.assigns.steps)
    socket = assign(socket, steps: steps)

    case Bench.from_plan(
           Map.new(Enum.with_index(steps), fn {step, i} -> {Integer.to_string(i), step} end),
           socket.assigns.node,
           socket.assigns.plugin_drivers,
           Enum.map(Connections.connected(), & &1.node)
         ) do
      {:error, message} ->
        {:noreply, assign(socket, error: message, result: nil)}

      {:ok, phases} ->
        pid = self()
        ref = make_ref()
        node = socket.assigns.node

        # Monitored, not linked: a crash in the run must not take the page down,
        # and the :DOWN message clears the busy state even if no result comes.
        {_task, mon} =
          spawn_monitor(fn ->
            send(pid, {:beamdash_bench_done, ref, run(phases, pid, ref, node)})
          end)

        Process.send_after(self(), {:beamdash_bench_tick, ref}, progress_tick_ms())

        {:noreply,
         assign(socket,
           running: true,
           progress: nil,
           run_ref: ref,
           run_mon: mon,
           result: nil,
           error: nil
         )}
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
  def handle_info({:beamdash_target, {:connected, node}}, socket),
    do: {:noreply, assign(socket, status: :connected, node: node)}

  def handle_info({:beamdash_target, {:disconnected, _}}, socket),
    do: {:noreply, assign(socket, status: :disconnected, node: nil)}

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

  # The run tells the page when each phase starts; a tick refreshes the bar while it runs
  def handle_info(
        {:beamdash_bench_phase, ref, n, total, label, duration_ms},
        %{assigns: %{run_ref: ref}} = socket
      ) do
    progress = %{
      n: n,
      total: total,
      label: label,
      duration_ms: duration_ms,
      started: mono_ms(),
      elapsed_ms: 0,
      percent: 0
    }

    {:noreply, assign(socket, progress: progress)}
  end

  def handle_info({:beamdash_bench_tick, ref}, %{assigns: %{run_ref: ref} = assigns} = socket) do
    Process.send_after(self(), {:beamdash_bench_tick, ref}, progress_tick_ms())
    {:noreply, assign(socket, progress: progress_now(assigns.progress))}
  end

  def handle_info({:beamdash_bench_phase, _stale, _n, _total, _label, _ms}, socket),
    do: {:noreply, socket}

  def handle_info({:beamdash_bench_tick, _stale}, socket), do: {:noreply, socket}

  # The run's process ended without sending a result (it crashed or was killed).
  def handle_info({:DOWN, mon, :process, _pid, reason}, %{assigns: %{run_mon: mon}} = socket) do
    {:noreply,
     socket
     |> assign(result: nil, error: "The run stopped: #{Exception.format_exit(reason)}")
     |> finish()}
  end

  def handle_info({:DOWN, _mon, :process, _pid, _reason}, socket), do: {:noreply, socket}

  # The scenario rows are a stream, so they are loaded again to show the new zone.
  def handle_info({:beamdash_timezone, zone}, socket),
    do: {:noreply, socket |> assign(timezone: zone) |> load_scenarios()}

  # the other messages of the "settings" topic
  def handle_info(_message, socket), do: {:noreply, socket}

  defp finish(socket),
    do: assign(socket, running: false, progress: nil, run_ref: nil, run_mon: nil)

  defp progress_tick_ms, do: 250
  defp mono_ms, do: System.monotonic_time(:millisecond)

  # The bar as of now: time and percent of the phase that is running
  defp progress_now(%{duration_ms: duration_ms, started: started} = progress) do
    elapsed = min(mono_ms() - started, duration_ms)

    %{
      progress
      | elapsed_ms: elapsed,
        percent: div(elapsed * 100, max(duration_ms, 1))
    }
  end

  defp progress_now(nil), do: nil

  # Whole seconds, or milliseconds for a phase under a second
  defp bar_time(ms) when ms < 1000, do: "#{ms} ms"
  defp bar_time(ms), do: "#{div(ms, 1000)} s"

  defp progress_text(nil), do: "Starting…"

  defp progress_text(p),
    do:
      "Phase #{p.n} of #{p.total}: #{p.label}, #{bar_time(p.elapsed_ms)} of #{bar_time(p.duration_ms)}"

  # A crash in a driver is already counted as an error per call. This catches
  # what escapes the runner, of any kind, so Run is never left disabled.
  defp run(phases, owner, ref, node) do
    on_phase = fn n, total, phase ->
      send(owner, {:beamdash_bench_phase, ref, n, total, phase.label, phase.duration_ms})
    end

    {:ok, Map.put(Bench.run_plan(phases, owner: owner, on_phase: on_phase), :node, node)}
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
                stages: stage_maps(phase.stages),
                checks_total: phase.step.checks_total,
                checks_passed: phase.step.checks_passed,
                check_pct: phase.step.check_pct,
                rate: phase.rate,
                duration_ms: phase.duration_ms,
                ok: phase.step.ok,
                errors: phase.step.errors,
                rps: phase.step.rps,
                error_rate: phase.step.error_rate,
                min_us: phase.step.min_us,
                avg_us: phase.step.avg_us,
                p50_us: phase.step.p50_us,
                p90_us: phase.step.p90_us,
                p95_us: phase.step.p95_us,
                p99_us: phase.step.p99_us,
                thresholds: phase.thresholds,
                max_us: phase.step.max_us,
                series: phase.step.series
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

  # The list is a stream, so the page keeps no copy of it. Only the ids are kept, to check
  # that an id a client sends is one the page listed.
  defp load_scenarios(socket) do
    list = if connected?(socket), do: recent_scenarios(), else: []

    socket
    |> stream(:scenarios, list, reset: true)
    |> assign(scenario_count: length(list), scenario_ids: MapSet.new(list, & &1.id))
  end

  defp listed_id(socket, id) do
    with {int, ""} <- Integer.parse(to_string(id)),
         true <- MapSet.member?(socket.assigns.scenario_ids, int) do
      {:ok, int}
    else
      _ -> :error
    end
  end

  defp recent_scenarios do
    if storing?(), do: Store.query(:bench_scenarios, limit: @listed_scenarios), else: []
  end

  defp storing?, do: Process.whereis(Store) != nil

  ## The step list, as typed. Entries are string-keyed maps, one per step.

  @step_fields ~w(type targets label concurrency duration stages rate max_p95_ms max_errors min_checks module function args
                  method url media_type body expect check query params driver plugin_args headers curl panel)

  ## The RPC step's module and function dropdowns (as the Trace page lists them)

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

  # Every loaded module the form can write back to the same module, by its form name.
  defp module_options(modules) do
    modules
    |> Enum.filter(fn {mod, _, _} -> suggestable?(mod) end)
    |> Enum.map(fn {mod, _, _} -> module_name(mod) end)
    |> Enum.sort()
  end

  # The step's module's exported functions, one per name (its arities go in the label).
  defp step_functions(modules, step) do
    case find_module(modules, step["module"]) do
      {:ok, mod} ->
        modules
        |> FunctionList.functions_of(mod)
        |> Enum.filter(fn {_fun, _arity, exported?} -> exported? end)
        |> Enum.group_by(fn {fun, _, _} -> Atom.to_string(fun) end, fn {_, arity, _} -> arity end)
        |> Enum.sort()

      :error ->
        []
    end
  end

  # What one RPC step's dropdowns show, computed once per render.
  defp picks(modules, step) do
    %{
      loaded?: match?({:ok, _}, find_module(modules, step["module"])),
      functions: step_functions(modules, step)
    }
  end

  # A module change makes the function of the old module meaningless, so it is cleared.
  defp reset_functions_of_changed_modules(old, new) when length(old) == length(new) do
    Enum.zip_with(old, new, fn o, n ->
      if o["module"] == n["module"], do: n, else: Map.put(n, "function", "")
    end)
  end

  defp reset_functions_of_changed_modules(_old, new), do: new

  # A method that sends no body hides the body field, so a body typed for a body method is
  # cleared when the method changes to one of those: the page cannot show it, or fix it.
  defp clear_hidden_bodies(old, new) when length(old) == length(new) do
    Enum.zip_with(old, new, fn o, n ->
      if o["method"] != n["method"] and n["method"] not in ~w(post put patch),
        do: Map.put(n, "body", ""),
        else: n
    end)
  end

  defp clear_hidden_bodies(_old, new), do: new

  defp step_index(raw, socket) do
    case Integer.parse(to_string(raw)) do
      {i, ""} when i >= 0 and i < length(socket.assigns.steps) -> {:ok, i}
      _ -> :error
    end
  end

  defp http_panel(%{"panel" => "curl"}), do: "curl"
  defp http_panel(_step), do: "context"

  defp header_map(%{"headers" => headers}) when is_map(headers), do: headers
  defp header_map(_step), do: %{}

  # The header rows of a step as {key, row}, in the order they were added
  defp header_rows(step) do
    step
    |> header_map()
    |> Enum.filter(fn {_key, row} -> is_map(row) end)
    |> Enum.sort_by(fn {key, _row} -> index(key) end)
  end

  defp blank_step do
    Map.new(@step_fields, fn
      "type" -> {"type", "rpc"}
      "targets" -> {"targets", "active"}
      "concurrency" -> {"concurrency", "4"}
      "duration" -> {"duration", "10"}
      "method" -> {"method", "get"}
      "media_type" -> {"media_type", "application/json"}
      "headers" -> {"headers", %{}}
      field -> {field, ""}
    end)
  end

  # The open step stays open when a step before it is removed; if it is the one removed,
  # the step that takes its place (or the last one) opens.
  defp after_removal(nil, _removed, _count), do: nil
  defp after_removal(editing, removed, _count) when removed < editing, do: editing - 1
  defp after_removal(editing, removed, count) when removed == editing, do: min(editing, count - 1)
  defp after_removal(editing, _removed, _count), do: editing

  # One line about a step that is not open: its type and target, and its workers and duration.
  defp step_summary(step) do
    what =
      case step["type"] do
        "rpc" ->
          "RPC " <>
            present(
              Enum.join(Enum.reject([step["module"], step["function"]], &(&1 in [nil, ""])), ":"),
              "no function picked"
            ) <>
            case step["targets"] do
              "all" -> " on all connected nodes"
              "round_robin" -> " round robin over the connected nodes"
              _ -> ""
            end

        "http" ->
          "HTTP #{String.upcase(step["method"] || "get")} " <> present(step["url"], "no URL")

        "sql" ->
          "PostgreSQL " <> present(String.slice(step["query"] || "", 0, 60), "no query")

        "plugin" ->
          "Plugin driver " <> present(step["driver"], "none picked")

        _ ->
          "Step"
      end

    if present(step["stages"], nil) do
      "#{what} · stages #{String.trim(step["stages"])}"
    else
      "#{what} · #{present(step["concurrency"], "?")} workers · #{present(step["duration"], "?")} s"
    end
  end

  defp present(value, fallback) when value in [nil, ""], do: fallback
  defp present(value, _fallback), do: to_string(value)

  # Phoenix sends the steps as a map of index to entry, with other form fields beside it.
  # Each entry is merged into the step on the page at its index (`base`), so a field the form
  # did not send, because it is shown only for some values, keeps the value it had.
  defp steps_from(params, base \\ []) do
    case Map.get(params, "steps") do
      steps when is_map(steps) ->
        # a client can send anything: only map entries are steps, and at most @max_steps are shown
        entries =
          steps
          |> Enum.sort_by(fn {key, _} -> index(key) end)
          |> Enum.filter(fn {_key, entry} -> is_map(entry) end)
          |> Enum.take(@max_steps)
          |> Enum.map(fn {key, entry} -> Map.merge(base_step(base, key), clean_entry(entry)) end)

        if entries == [], do: [blank_step()], else: entries

      _ ->
        [blank_step()]
    end
  end

  # A client can send any value: only the step's own fields are kept, and a field keeps its value
  # only when it has the type the page uses (a string, or the header rows as a map).
  defp clean_entry(entry) do
    Enum.reduce(@step_fields, %{}, fn
      "headers", acc ->
        case entry["headers"] do
          rows when is_map(rows) -> Map.put(acc, "headers", clean_rows(rows))
          _ -> acc
        end

      field, acc ->
        case entry[field] do
          value when is_binary(value) -> Map.put(acc, field, value)
          _ -> acc
        end
    end)
  end

  defp clean_rows(rows) do
    for {key, row} <- rows, is_binary(key), is_map(row), into: %{} do
      {key,
       %{
         "name" => text_value(row["name"]),
         "value" => text_value(row["value"])
       }}
    end
  end

  defp text_value(value) when is_binary(value), do: value
  defp text_value(_value), do: ""

  defp base_step(base, key) do
    i = index(key)
    if i >= 0, do: Enum.at(base, i, blank_step()), else: blank_step()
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
        picks:
          Map.new(Enum.with_index(assigns.steps), fn {step, i} ->
            {i, picks(assigns.modules, step)}
          end),
        module_options: module_options(assigns.modules),
        step_fields: @step_fields
      )

    ~H"""
    <div class="bench-page">
      <h2>Bench</h2>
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
        class="bench-card bench-scenarios"
        aria-label="Saved scenarios"
      >
        <h2>Saved scenarios</h2>
        <p :if={!storing?()} class="muted small">
          Storing is off, so scenarios cannot be saved or loaded.
        </p>
        <p :if={@loaded} class="muted small" role="status">Open: “{@loaded}”.</p>

        <p :if={storing?() and @scenario_count == 0} class="muted small">
          No saved scenarios yet. Set up the steps below and save them with a name.
        </p>
        <table :if={@scenario_count > 0} class="bench-results">
          <thead>
            <tr>
              <th>Name</th>
              <th>Saved</th>
              <th>Steps</th>
              <th></th>
            </tr>
          </thead>
          <tbody id="bench-scenario-rows" phx-update="stream">
            <tr :for={{dom_id, scenario} <- @streams.scenarios} id={dom_id}>
              <td>{scenario.data["name"]}</td>
              <td>{format_at(scenario.at, @timezone)}</td>
              <td>{map_size(scenario.data["steps"] || %{})}</td>
              <td class="bench-scenario-actions">
                <button
                  type="button"
                  class="icon-btn"
                  phx-click="load_scenario"
                  phx-value-id={scenario.id}
                  aria-label={"Load scenario #{scenario.data["name"]}"}
                  title="Load this scenario"
                >
                  <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                    <path d="M12 3v12m0 0-4-4m4 4 4-4M4 15v4h16v-4" />
                  </svg>
                </button>
                <button
                  type="button"
                  class="icon-btn"
                  phx-click="delete_scenario"
                  phx-value-id={scenario.id}
                  data-confirm={"Delete the scenario #{scenario.data["name"]}?"}
                  aria-label={"Delete scenario #{scenario.data["name"]}"}
                  title="Delete this scenario"
                >
                  <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                    <path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3" />
                  </svg>
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </section>

      <section
        :if={@tab == :configure}
        id="bench-editor"
        class="bench-card bench-editor"
        aria-label="Edit scenario"
      >
        <h2>Edit scenario</h2>
        <button
          :if={@loaded}
          type="button"
          phx-click="close_scenario"
          class="bench-icon bench-scenario-close"
          aria-label="Close this scenario and start a new one"
          title="Close this scenario and start a new one"
        >
          <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
            <path d="M6 6l12 12M18 6 6 18" />
          </svg>
        </button>
        <p class="muted small">
          Saved scenarios are kept in plain text on this machine. To keep a secret out of a
          scenario, write it as {"{{$env:NAME}}"} in a header or a URL, and set NAME where
          beamdash runs: the scenario keeps the name, and the value is read when a call runs.
        </p>
        <form id="bench-save" phx-submit="save_scenario" class="bench-save">
          <label>
            Name
            <input
              type="text"
              name="name"
              value={@scenario_name}
              maxlength="60"
              placeholder="Leave blank for an automatic name"
            />
          </label>
          <button type="submit" disabled={!storing?()}>Save scenario</button>
          <button
            type="submit"
            form="bench-form"
            id="bench-run"
            disabled={@running or @status != :connected}
          >
            {if @running, do: "Running…", else: "Run scenario"}
          </button>
        </form>

        <form
          id="bench-form"
          role="tabpanel"
          phx-change="change"
          phx-submit="run"
          class="bench-form"
        >
          <h2>Steps</h2>
          <fieldset
            :for={{step, i} <- Enum.with_index(@steps)}
            class={["bench-step", i == @editing && "bench-step-open"]}
            id={"bench-step-#{i}"}
          >
            <legend>Step {i + 1}</legend>

            <div :if={i == @editing}>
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
                <label :if={step["type"] == "rpc"}>
                  Send to
                  <select name={"steps[#{i}][targets]"}>
                    <option value="active" selected={step["targets"] not in ["all", "round_robin"]}>
                      Active node
                    </option>
                    <option value="all" selected={step["targets"] == "all"}>
                      All connected nodes
                    </option>
                    <option value="round_robin" selected={step["targets"] == "round_robin"}>
                      Round robin nodes
                    </option>
                  </select>
                </label>
                <label>
                  Label (optional)
                  <input type="text" name={"steps[#{i}][label]"} value={step["label"]} />
                </label>
                <label>
                  Workers
                  <input
                    type="number"
                    name={"steps[#{i}][concurrency]"}
                    value={step["concurrency"]}
                    title="Fixed workers. Ignored when Stages is set"
                    min="1"
                    max="50"
                  />
                </label>
                <label>
                  Duration (seconds)
                  <input
                    type="number"
                    name={"steps[#{i}][duration]"}
                    value={step["duration"]}
                    title="Fixed duration. Ignored when Stages is set"
                    min="1"
                    max="60"
                  />
                </label>
                <label>
                  Stages
                  <input
                    type="text"
                    name={"steps[#{i}][stages]"}
                    value={step["stages"]}
                    title="seconds:workers pairs, e.g. 10:5 30:20: ramp to 5 workers in 10 s, then to 20 over the next 30 s. The peak is reached only at the end of its stage, so hold a level with a stage at that level (10:20 30:20). Replaces Workers and Duration"
                    placeholder="10:5 30:20"
                  />
                </label>
                <label>
                  Rate (passes/s)
                  <input
                    type="number"
                    name={"steps[#{i}][rate]"}
                    value={step["rate"]}
                    title="Blank runs as fast as possible (closed loop)"
                    placeholder="closed loop"
                    min="1"
                    max="10000"
                  />
                </label>
                <label>
                  Max p95 (ms)
                  <input
                    type="number"
                    name={"steps[#{i}][max_p95_ms]"}
                    value={step["max_p95_ms"]}
                    title="The run fails this step when its 95th percentile latency is above this"
                    placeholder="no limit"
                    min="1"
                  />
                </label>
                <label>
                  Max errors (%)
                  <input
                    type="number"
                    name={"steps[#{i}][max_errors]"}
                    value={step["max_errors"]}
                    title="The run fails this step when more of its calls fail than this share"
                    placeholder="no limit"
                    min="0"
                    max="100"
                  />
                </label>
                <label>
                  Min checks (%)
                  <input
                    type="number"
                    name={"steps[#{i}][min_checks]"}
                    value={step["min_checks"]}
                    title="The run fails this step when fewer of its checks pass than this share"
                    placeholder="no limit"
                    min="0"
                    max="100"
                  />
                </label>
              </div>

              <div :if={step["type"] == "rpc"} class="bench-opts bench-rpc">
                <label class="bench-dropdown">
                  Module
                  <div
                    id={"bench-module-#{i}"}
                    class="combobox"
                    phx-hook="FormCombobox"
                    data-options={Jason.encode!(Enum.map(@module_options, &[&1, &1]))}
                  >
                    <input
                      type="text"
                      name={"steps[#{i}][module]"}
                      value={step["module"]}
                      autocomplete="off"
                      role="combobox"
                      aria-autocomplete="list"
                      aria-expanded="false"
                      aria-controls={"bench-module-options-#{i}"}
                      placeholder="Type or pick a module"
                    />
                    <ul
                      id={"bench-module-options-#{i}"}
                      class="combobox-list"
                      role="listbox"
                      phx-update="ignore"
                      hidden
                    >
                    </ul>
                  </div>
                </label>
                <label class="bench-dropdown">
                  Function
                  <div
                    id={"bench-function-#{i}"}
                    class="combobox"
                    phx-hook="FormCombobox"
                    data-options={
                      Jason.encode!(
                        Enum.map(@picks[i].functions, fn {fun, arities} ->
                          [fun, "#{fun}/#{Enum.join(arities, ", ")}"]
                        end)
                      )
                    }
                  >
                    <input
                      type="text"
                      name={"steps[#{i}][function]"}
                      value={step["function"]}
                      autocomplete="off"
                      role="combobox"
                      aria-autocomplete="list"
                      aria-expanded="false"
                      aria-controls={"bench-function-options-#{i}"}
                      placeholder={
                        if @picks[i].loaded?,
                          do: "Type or pick a function",
                          else: "Type a function name"
                      }
                    />
                    <ul
                      id={"bench-function-options-#{i}"}
                      class="combobox-list"
                      role="listbox"
                      phx-update="ignore"
                      hidden
                    >
                    </ul>
                  </div>
                </label>
                <label>
                  Arguments (JSON list)
                  <input
                    type="text"
                    name={"steps[#{i}][args]"}
                    value={step["args"]}
                    title="A JSON list. Strings arrive as binaries"
                    placeholder="[]"
                  />
                </label>
              </div>

              <div :if={step["type"] == "http"} class="bench-opts">
                <input type="hidden" name={"steps[#{i}][panel]"} value={http_panel(step)} />
                <div
                  class="seg bench-panel-switch"
                  role="tablist"
                  aria-label={"Request source for step #{i + 1}"}
                >
                  <button
                    :for={{value, label} <- [{"curl", "Import curl"}, {"context", "Context"}]}
                    type="button"
                    role="tab"
                    aria-selected={if http_panel(step) == value, do: "true", else: "false"}
                    class={["seg-btn", http_panel(step) == value && "active"]}
                    phx-click="http_panel"
                    phx-value-index={i}
                    phx-value-panel={value}
                  >
                    {label}
                  </button>
                </div>
                <fieldset :if={http_panel(step) == "curl"} class="bench-curl">
                  <legend>Import from curl</legend>
                  <textarea
                    name={"steps[#{i}][curl]"}
                    rows="3"
                    spellcheck="false"
                    class="bench-body"
                    aria-label="curl command to import"
                  >{step["curl"]}</textarea>
                  <div>
                    <button
                      type="button"
                      phx-click="import_curl"
                      phx-value-index={i}
                      class="bench-icon"
                      aria-label={"Import curl into step #{i + 1}"}
                      title="Import the curl command into this step"
                    >
                      <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 3v12m0 0-4-4m4 4 4-4M4 15v4h16v-4" /></svg>
                    </button>
                  </div>
                </fieldset>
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
                <div
                  :if={http_panel(step) == "context" and step["method"] in ~w(post put patch)}
                  class="bench-body-field"
                >
                  <label>
                    Media type
                    <select name={"steps[#{i}][media_type]"}>
                      <option
                        :for={{value, name} <- Bench.media_types()}
                        value={value}
                        selected={(step["media_type"] || "application/json") == value}
                      >
                        {name}
                      </option>
                    </select>
                  </label>
                  <label>
                    Body (JSON may hold generators) <textarea
                      name={"steps[#{i}][body]"}
                      rows="10"
                      spellcheck="false"
                      class="bench-body"
                    >{step["body"]}</textarea>
                  </label>
                  <div
                    :if={(step["media_type"] || "application/json") == "application/json"}
                    class="bench-body-tools"
                  >
                    <button
                      type="button"
                      phx-click="format_body"
                      phx-value-index={i}
                      class="bench-icon"
                      aria-label={"Format JSON of step #{i + 1}"}
                      title="Format JSON"
                    >
                      <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M4 6h16M4 12h10M4 18h16" /></svg>
                    </button>
                  </div>
                </div>
                <fieldset class="bench-headers">
                  <legend>Request headers</legend>
                  <table :if={header_rows(step) != []}>
                    <thead>
                      <tr>
                        <th scope="col">Name</th>
                        <th scope="col">Value</th>
                        <th scope="col"></th>
                      </tr>
                    </thead>
                    <tbody>
                      <tr :for={{row_key, row} <- header_rows(step)}>
                        <td>
                          <input
                            type="text"
                            name={"steps[#{i}][headers][#{row_key}][name]"}
                            value={row["name"]}
                            placeholder="X-Request-Id"
                            aria-label="Header name"
                          />
                        </td>
                        <td>
                          <input
                            type="text"
                            name={"steps[#{i}][headers][#{row_key}][value]"}
                            value={row["value"]}
                            aria-label="Header value"
                          />
                        </td>
                        <td>
                          <button
                            type="button"
                            class="icon-btn"
                            phx-click="remove_header"
                            phx-value-index={i}
                            phx-value-row={row_key}
                            aria-label="Remove header"
                            title="Remove this header"
                          >
                            <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                              <path d="M6 6l12 12M18 6 6 18" />
                            </svg>
                          </button>
                        </td>
                      </tr>
                    </tbody>
                  </table>
                  <div>
                    <button
                      type="button"
                      phx-click="add_header"
                      phx-value-index={i}
                      class="bench-icon"
                      aria-label={"Add header to step #{i + 1}"}
                      title="Add header"
                    >
                      <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 5v14M5 12h14" /></svg>
                    </button>
                  </div>
                </fieldset>
                <label>
                  Expected status
                  <input
                    type="text"
                    name={"steps[#{i}][expect]"}
                    value={step["expect"]}
                    placeholder="200 (empty: any 2xx)"
                  />
                </label>
                <label>
                  Check: body contains
                  <input
                    type="text"
                    name={"steps[#{i}][check]"}
                    value={step["check"]}
                    title="A check is counted apart from errors: a response without this text fails the check, not the call"
                    placeholder="optional"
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
                  <input
                    type="text"
                    name={"steps[#{i}][params]"}
                    value={step["params"]}
                    placeholder="[]"
                  />
                </label>
                <p class="muted small">
                  Runs against the database itself: point it at one you can load.
                </p>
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
                  Arguments (JSON object)
                  <input
                    type="text"
                    name={"steps[#{i}][plugin_args]"}
                    value={step["plugin_args"]}
                    placeholder="{}"
                  />
                </label>
              </div>
            </div>

            <div :if={i != @editing} class="bench-summary">
              <p class="bench-summary-text">
                <strong :if={step["label"] not in [nil, ""]}>{step["label"]}</strong>
                {step_summary(step)}
              </p>
              <input
                :for={field <- @step_fields -- ["headers"]}
                type="hidden"
                name={"steps[#{i}][#{field}]"}
                value={step[field]}
              />
              <span :for={{row_key, row} <- header_rows(step)}>
                <input
                  type="hidden"
                  name={"steps[#{i}][headers][#{row_key}][name]"}
                  value={row["name"]}
                />
                <input
                  type="hidden"
                  name={"steps[#{i}][headers][#{row_key}][value]"}
                  value={row["value"]}
                />
              </span>
            </div>

            <button
              :if={i != @editing}
              type="button"
              phx-click="edit_step"
              phx-value-index={i}
              aria-label={"Edit step #{i + 1}"}
              title="Edit this step"
              class="bench-icon"
            >
              <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                <path d="M4 20h4L19 9l-4-4L4 16v4zM14 6l4 4" />
              </svg>
            </button>
            <button
              :if={i == @editing}
              type="button"
              phx-click="save_step"
              aria-label={"Save step #{i + 1}"}
              title="Save this step"
              class="bench-icon"
            >
              <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                <path d="M5 12l4 4 10-10" />
              </svg>
            </button>
            <button
              type="button"
              phx-click="remove_step"
              phx-value-index={i}
              disabled={length(@steps) == 1}
              aria-label={"Remove step #{i + 1}"}
              title="Remove this step"
              class="bench-icon danger"
            >
              <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false">
                <path d="M4 7h16M10 11v6M14 11v6M6 7l1 13h10l1-13M9 7V4h6v3" />
              </svg>
            </button>
          </fieldset>

          <div class="bench-actions">
            <button
              type="button"
              phx-click="add_step"
              disabled={length(@steps) >= 20}
              class="bench-icon"
              aria-label="Add step"
              title="Add a step"
            >
              <svg viewBox="0 0 24 24" aria-hidden="true" focusable="false"><path d="M12 5v14M5 12h14" /></svg>
            </button>
          </div>
          <div :if={@running} class="bench-progress">
            <p id="bench-progress-text" role="status">{progress_text(@progress)}</p>
            <%!-- no value until the first phase starts: the bar is then indeterminate --%>
            <progress
              id="bench-progress"
              value={@progress && @progress.percent}
              max="100"
              aria-label="Run progress"
            ></progress>
          </div>
        </form>
      </section>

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
            example <code>[[1, 2, 3]]</code>, which is one list argument. Atoms are not JSON
            values, so a function that takes an atom cannot be called here. Typing a module lists the modules the node has
            loaded that match; pick one to fill the field. Once the module is loaded, its
            functions are listed under the function field, and a click fills it in.
            "Send to" <em>All connected nodes</em>
            runs the step on each connected node, one
            after another, with its own result for each node. <em>Round robin nodes</em> keeps
            one step, and each call goes to the next connected node in turn.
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
            8 random letters and digits; <code>[4, 12]</code> for a length range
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
          purged by age (ten years) or by count (1,000 scenarios). A name is unique: saving a name
          that is already saved replaces that scenario. Delete, in the same list, removes one.
        </p>

        <h2>Reading the results</h2>
        <dl>
          <dt>Workers and Rate</dt>
          <dd>The concurrency of the step and its target rate, or closed loop.</dd>
          <dt>OK and Errors</dt>
          <dd>Calls that succeeded and calls that failed, by the step's own rule.</dd>
          <dt>Calls/s</dt>
          <dd>Calls per second over the run time, successful and failed together.</dd>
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
            <th>Thresholds</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={{phase, n} <- Enum.with_index(@result.phases, 1)}>
            <td>{n}. {phase.label}</td>
            <td>
              {if phase.stages, do: "stages " <> stages_text(phase.stages), else: phase.concurrency}
            </td>
            <td>{phase.rate || "closed loop"}</td>
            <td>{phase.duration_ms / 1000} s</td>
            <td>{phase.step.ok}</td>
            <td>{phase.step.errors}</td>
            <td>{phase.step.rps}</td>
            <td>{ms(phase.step.p50_us)}</td>
            <td>{ms(phase.step.p99_us)}</td>
            <td>{ms(phase.step.max_us)}</td>
            <td class="bench-error">{phase.step.last_error || "–"}</td>
            <td>
              <span :for={v <- phase.thresholds} class={["bench-verdict", v.pass && "pass"]}>
                {if v.pass, do: "✓", else: "✗"} {v.name} ({v.actual})
              </span>
              <span :if={phase.thresholds == []} class="muted">–</span>
            </td>
          </tr>
        </tbody>
      </table>

      <section :if={@recent != []} id="bench-recent" class="bench-card" aria-label="Recent runs">
        <h2>Recent runs</h2>
        <table class="bench-results">
          <thead>
            <tr>
              <th>When</th>
              <th>Node</th>
              <th>Steps</th>
              <th><span class="sr-only">Delete</span></th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={run <- @recent}
              phx-click="show_run"
              phx-value-id={run.id}
              class={if @run_detail && @run_detail.id == run.id, do: "selected"}
            >
              <td>
                <button
                  type="button"
                  class="link-btn"
                  aria-label={"Details of the run at #{format_at(run.at, @timezone)}"}
                >
                  {format_at(run.at, @timezone)}
                </button>
              </td>
              <td>{run.node}</td>
              <td class="bench-run-steps">
                <span
                  :if={run_verdict(run)}
                  class={["bench-verdict", run_verdict(run) == :pass && "pass"]}
                >
                  {if run_verdict(run) == :pass,
                    do: "✓ thresholds passed",
                    else: "✗ thresholds failed"}
                </span>
                <div :for={p <- run.data["phases"] || []}>
                  {p["label"]}: {workers_text(p)}, {p["rate"] || "closed loop"}, {p["ok"]} OK / {p[
                    "errors"
                  ]} errors, p99 {ms(p["p99_us"])} ms
                </div>
              </td>
              <td>
                <button
                  type="button"
                  class="icon-btn"
                  phx-click="delete_run"
                  phx-value-id={run.id}
                  data-confirm="Delete this run from the history?"
                  aria-label={"Delete the run at #{format_at(run.at, @timezone)}"}
                  title="Delete this run"
                >
                  ✕
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </section>

      <dialog
        :if={@run_detail}
        id="bench-run-dialog"
        class="bench-modal"
        aria-labelledby="bench-run-title"
        phx-hook="RunDialog"
        phx-mounted={JS.ignore_attributes("open")}
      >
        <div class="bench-modal-body">
          <div class="bench-detail-head">
            <h2 id="bench-run-title">Run at {format_at(@run_detail.at, @timezone)}</h2>
            <button
              type="button"
              phx-click="close_run"
              class="small-btn secondary"
              aria-label="Close details"
            >
              ×
            </button>
          </div>
          <p class="muted small">
            {@run_detail.node} · {Float.round((@run_detail.data["elapsed_ms"] || 0) / 1000, 1)} s in all
          </p>

          <h3 class="bench-k6-title">Summary</h3>
          <pre id="bench-k6-summary" class="bench-k6">{k6_summary(@run_detail)}</pre>

          <div
            :for={{p, n} <- Enum.with_index(@run_detail.data["phases"] || [], 1)}
            class="bench-detail-phase"
          >
            <h3>{n}. {p["label"]}</h3>
            <p class="muted small">
              {workers_text(p)}, {p["rate"] || "closed loop"}, {p["ok"]} OK / {p["errors"]} errors, p99 {ms(
                p["p99_us"]
              )} ms
            </p>
            <p :if={!is_list(p["series"]) or p["series"] == []} class="muted small">
              No graphs: this run was saved before graphs were kept.
            </p>
            <div :if={is_list(p["series"]) and p["series"] != []} class="bench-charts">
              <.run_chart
                series={p["series"]}
                label="Calls per second"
                lines={[{"calls", "line-main", "calls"}, {"errors", "line-err", "errors"}]}
              />
              <.run_chart
                series={p["series"]}
                label="Errors per second"
                lines={[{"errors", "line-err", "errors"}]}
              />
              <.run_chart
                series={p["series"]}
                label="Latency per second (ms)"
                lines={[{"avg_ms", "line-main", "average"}, {"max_ms", "line-dash", "max"}]}
              />
              <.run_chart
                :if={has_workers?(p["series"])}
                series={p["series"]}
                label="Workers per second"
                lines={[{"workers", "line-main", "workers"}]}
              />
            </div>
          </div>
        </div>
      </dialog>
    </div>
    """
  end

  attr :series, :list, required: true
  attr :label, :string, required: true
  attr :lines, :list, required: true

  # One line per series key, scaled to the largest value of any of them.
  defp run_chart(assigns) do
    values = for p <- assigns.series, {key, _class, _name} <- assigns.lines, do: p[key] || 0
    max_v = Enum.max([1 | values])
    assigns = assign(assigns, max_v: max_v, seconds: length(assigns.series))

    ~H"""
    <figure class="bench-chart">
      <figcaption>
        {@label} <span class="muted small">over {@seconds} s, max {@max_v}</span>
      </figcaption>
      <svg viewBox="0 0 320 90" preserveAspectRatio="none" role="img" aria-label={@label}>
        <polyline
          :for={{key, class, _name} <- @lines}
          class={class}
          points={chart_points(@series, key, @max_v)}
        />
      </svg>
      <ul class="bench-legend">
        <li :for={{_key, class, name} <- @lines}>
          <span class={["swatch", class]} aria-hidden="true"></span>{name}
        </li>
      </ul>
    </figure>
    """
  end

  # Runs saved before workers were kept have no "workers" in their points
  defp has_workers?([%{"workers" => _} | _]), do: true
  defp has_workers?(_series), do: false

  # One second has one point: it is drawn across the whole width, so it still shows as a line.
  defp chart_points(series, key, max_v) do
    n = length(series)
    step = if n > 1, do: 320 / (n - 1), else: 0

    points =
      series
      |> Enum.with_index()
      |> Enum.map(fn {p, i} ->
        {Float.round(i * step * 1.0, 1), Float.round(90 - (p[key] || 0) / max_v * 90, 1)}
      end)

    points = if n == 1, do: points ++ [{320.0, elem(hd(points), 1)}], else: points
    Enum.map_join(points, " ", fn {x, y} -> "#{x},#{y}" end)
  end

  # The run's numbers in the layout of k6's end-of-test summary: one line per metric, with
  # its values after dot leaders. Old runs saved without the newer numbers show dashes.
  defp k6_summary(run) do
    lines =
      run.data
      |> Map.get("phases", [])
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {p, n} ->
        calls = (p["ok"] || 0) + (p["errors"] || 0)

        [
          "  #{n}. #{p["label"]}",
          k6_line(
            "call duration",
            "avg=#{t(p["avg_us"])} min=#{t(p["min_us"])} med=#{t(p["p50_us"])} " <>
              "max=#{t(p["max_us"])} p(90)=#{t(p["p90_us"])} p(95)=#{t(p["p95_us"])}"
          ),
          k6_line("errors", "#{p["error_rate"] || "–"}% (#{p["errors"] || 0} of #{calls})"),
          k6_line("iterations", "#{calls} (#{p["rps"] || "–"}/s)")
        ] ++
          check_line(p) ++
          Enum.map(p["thresholds"] || [], fn v ->
            "    #{if v["pass"], do: "✓", else: "✗"} #{v["name"]} (#{v["actual"]})"
          end) ++ [""]
      end)

    elapsed = Float.round((run.data["elapsed_ms"] || 0) / 1000, 1)
    Enum.join(["  run: #{elapsed} s in all", "" | lines], "\n")
  end

  defp k6_line(name, value),
    do: "    " <> String.pad_trailing(name <> " ", 22, ".") <> " " <> value

  # A phase with checks shows how many passed; a phase without any shows nothing
  defp check_line(%{"checks_total" => total} = p) when is_integer(total) and total > 0,
    do: [k6_line("checks", "#{p["check_pct"]}% (#{p["checks_passed"]} of #{total})")]

  defp check_line(_phase), do: []

  defp t(nil), do: "–"
  defp t(us), do: "#{Float.round(us / 1000, 2)}ms"

  # :pass or :fail when the run set any thresholds, nil when it set none
  # Stages as the saved run keeps them: string-keyed maps, or nil for a fixed run
  defp stage_maps(nil), do: nil
  defp stage_maps(stages), do: Enum.map(stages, fn {ms, w} -> %{"ms" => ms, "workers" => w} end)

  defp stages_text(stages),
    do: Enum.map_join(stages, " ", fn {ms, w} -> "#{div(ms, 1000)}:#{w}" end)

  defp workers_text(%{"stages" => [_ | _] = stages}),
    do: "stages " <> stages_text(Enum.map(stages, &{&1["ms"], &1["workers"]}))

  defp workers_text(p), do: "#{p["workers"]} workers"

  defp run_verdict(run) do
    verdicts = Enum.flat_map(run.data["phases"] || [], &(&1["thresholds"] || []))

    cond do
      verdicts == [] -> nil
      Enum.all?(verdicts, & &1["pass"]) -> :pass
      true -> :fail
    end
  end

  defp ms(nil), do: "–"
  defp ms(us), do: Float.round(us / 1000, 2)

  defp format_at(at, zone) do
    at
    |> Beamdash.Clock.from_unix(:millisecond, zone)
    |> Beamdash.Clock.stamp(zone)
  end
end
