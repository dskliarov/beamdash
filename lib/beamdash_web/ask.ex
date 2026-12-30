defmodule BeamdashWeb.Ask do
  @moduledoc """
  `on_mount` hook behind the "Ask beamdash" box in the header of every
  tab (`BeamdashWeb.Layouts.header/1`): the typed question goes to
  `Beamdash.AskAdvisor` in the background; a clear answer navigates to
  that view, otherwise the likely views are listed under the box.
  `@ask` is `%{query, busy, options, error}`.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, push_navigate: 2]

  alias Beamdash.{AskAdvisor, ModuleCache, Target}

  @empty %{query: "", busy: nil, options: [], error: nil}

  def on_mount(:default, _params, _session, socket) do
    socket =
      socket
      |> assign(:ask, @empty)
      |> attach_hook(:ask_event, :handle_event, &handle_event/3)
      |> attach_hook(:ask_info, :handle_info, &handle_info/2)

    {:cont, socket}
  end

  @doc false
  def handle_event("ask", %{"ask_q" => q}, socket) do
    q = String.trim(q)

    if q == "" or socket.assigns.ask.busy do
      {:halt, socket}
    else
      ref = make_ref()
      parent = self()
      server = socket.assigns.conn.server

      spawn(fn ->
        result =
          try do
            AskAdvisor.ask(q, loaded_module(server, q))
          catch
            _, _ -> {:error, "#{Beamdash.Jev.name()} could not be reached. Try again."}
          end

        send(parent, {:beamdash_ask, ref, result})
      end)

      {:halt, assign(socket, :ask, %{@empty | query: q, busy: ref})}
    end
  end

  def handle_event("ask_close", _params, socket),
    do: {:halt, assign(socket, :ask, %{@empty | query: socket.assigns.ask.query})}

  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  def handle_info({:beamdash_ask, ref, result}, %{assigns: %{ask: %{busy: ref}}} = socket) do
    ask = %{socket.assigns.ask | busy: nil}

    case result do
      {:ok, %{go: path}} when is_binary(path) ->
        {:halt, socket |> assign(:ask, %{ask | query: ""}) |> push_navigate(to: path)}

      {:ok, %{options: []}} ->
        {:halt,
         assign(socket, :ask, %{
           ask
           | error: "No view of beamdash answers that. Try other words."
         })}

      {:ok, %{options: options}} ->
        {:halt, assign(socket, :ask, %{ask | options: options})}

      {:error, message} ->
        {:halt, assign(socket, :ask, %{ask | error: message})}
    end
  end

  # a late answer to a question asked before
  def handle_info({:beamdash_ask, _ref, _result}, socket), do: {:halt, socket}
  def handle_info(_message, socket), do: {:cont, socket}

  # The module list is fetched on first use, which can take a while over a slow
  # port-forward. Past this wait the question goes ahead without the module hint.
  @module_wait_ms 3_000

  defp loaded_module(server, q) do
    with %{status: :connected} <- Target.status(server),
         {:ok, mods} <- modules_within(@module_wait_ms) do
      AskAdvisor.module_in(q, Enum.map(mods, &elem(&1, 0)))
    else
      _ -> nil
    end
  end

  defp modules_within(ms) do
    # The task is linked, so an exit inside it would end the caller before it
    # could answer: it is caught in the task.
    task =
      Task.async(fn ->
        try do
          ModuleCache.modules()
        catch
          :exit, _ -> :unavailable
        end
      end)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> :timeout
    end
  end
end
