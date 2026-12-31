defmodule Beamdash.Format do
  @moduledoc """
  Display helpers. Everything that shows code takes a syntax, `:erlang` or
  `:elixir` (the UI toggle):

  | | `:erlang` | `:elixir` |
  |---|---|---|
  | function | `gen_server:loop/7`, `'Elixir.Foo':bar/1` | `:gen_server.loop/7`, `Foo.bar/1` |
  | term | `{ok,[1,2]}`, `#cart{total = 3}` | `{:ok, [1, 2]}`, `#cart{total: 3}` |
  """

  alias Beamdash.Record

  @type syntax :: :erlang | :elixir

  ## Functions and names

  def mfa(mfa, syntax \\ :erlang)

  # every function of a module (a wildcard trace)
  def mfa({m, :_, :_}, :erlang) when is_atom(m), do: "#{erl_atom(m)}:_/_"
  def mfa({m, :_, :_}, :elixir) when is_atom(m), do: "#{ex_module(m)}._/_"

  def mfa({m, f, a}, syntax) when is_atom(m) and is_atom(f) and is_integer(a),
    do: "#{fun_ref(m, f, syntax)}/#{a}"

  def mfa({m, f, args}, syntax) when is_atom(m) and is_atom(f) and is_list(args),
    do: mfa({m, f, length(args)}, syntax)

  def mfa(nil, _syntax), do: ""
  def mfa(other, syntax), do: term(other, syntax)

  # `mod:fun` / `Mod.fun`, without arity or arguments.
  defp fun_ref(m, f, :erlang), do: "#{erl_atom(m)}:#{erl_atom(f)}"

  defp fun_ref(m, f, :elixir) do
    fun = f |> inspect() |> String.trim_leading(":")
    "#{ex_module(m)}.#{fun}"
  end

  defp erl_atom(atom), do: atom |> :io_lib.write_atom() |> IO.chardata_to_string()

  defp ex_module(m) do
    case Atom.to_string(m) do
      "Elixir." <> mod -> mod
      _ -> inspect(m)
    end
  end

  @doc "A name for display (registered names, module lists): never quoted."
  def name(atom, syntax \\ :erlang)
  def name(nil, _syntax), do: nil

  def name(atom, :elixir) when is_atom(atom) do
    case Atom.to_string(atom) do
      "Elixir." <> mod -> mod
      other -> other
    end
  end

  def name(atom, :erlang) when is_atom(atom), do: Atom.to_string(atom)

  @doc "Registered name if there is one, otherwise the initial call."
  def label(%{registered_name: reg, initial_call: ic}, syntax \\ :erlang),
    do: name(reg, syntax) || mfa(ic, syntax)

  def pid(pid, syntax \\ :erlang)
  def pid(pid, :erlang) when is_pid(pid), do: pid |> :erlang.pid_to_list() |> List.to_string()
  def pid(pid, :elixir) when is_pid(pid), do: inspect(pid)
  def pid(pid, _syntax) when is_binary(pid), do: pid

  ## Terms

  @doc "One-line rendering of a term, cut at `max` characters."
  def term(term, syntax \\ :erlang, max \\ 160) do
    text =
      case syntax do
        :elixir -> inspect(term, limit: 20, printable_limit: 100, width: :infinity)
        :erlang -> erlang_text(term, line_length: 100_000, depth: 20, chars_limit: max * 2)
      end

    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  @doc "Full, pretty-printed rendering of a term."
  def pretty(term, syntax \\ :erlang, width \\ 100)

  def pretty(term, :elixir, width),
    do: inspect(term, pretty: true, limit: :infinity, printable_limit: 4096, width: width)

  def pretty(term, :erlang, width), do: erlang_text(term, line_length: width, depth: -1)

  # io_lib_pretty with record names and field names, as the Erlang shell
  # prints them. Records recovered by the trace agent become tuples again and
  # their field names are fed back through record_print_fun.
  defp erlang_text(term, opts) do
    {plain, defs} = Record.to_erlang(term)

    record_fun = fn tag, n ->
      case defs do
        %{{^tag, ^n} => fields} -> fields
        _ -> :no
      end
    end

    options =
      [
        column: 1,
        line_length: Keyword.fetch!(opts, :line_length),
        depth: Keyword.fetch!(opts, :depth),
        record_print_fun: record_fun,
        encoding: :unicode
      ] ++ if(opts[:chars_limit], do: [chars_limit: opts[:chars_limit]], else: [])

    plain |> :io_lib_pretty.print(options) |> IO.chardata_to_string()
  end

  ## Traces

  @doc "A traced call: `mod:fun(Arg, ...)` or `Mod.fun(arg, ...)`."
  def call(entry, syntax \\ :erlang)

  def call(%{mod: mod, fun: fun, args: args}, syntax) when is_list(args) and is_atom(mod) do
    fun_ref(mod, fun, syntax) <> "(" <> Enum.map_join(args, ", ", &term(&1, syntax, 60)) <> ")"
  end

  def call(%{mod: mod, fun: fun, arity: arity}, syntax), do: mfa({mod, fun, arity}, syntax)

  def result(result, syntax \\ :erlang)
  def result(:pending, _syntax), do: "…"
  def result({:return, value}, syntax), do: term(value, syntax)
  def result({:exception, {class, reason}}, :erlang), do: "#{class}:#{term(reason, :erlang)}"
  def result({:exception, {class, reason}}, :elixir), do: "#{class}: #{term(reason, :elixir)}"

  @doc "Wall-clock time in `zone` of a microsecond timestamp, `HH:MM:SS.mmm`."
  def time(nil, _zone), do: ""

  def time(us, zone) when is_integer(us),
    do: us |> Beamdash.Clock.from_unix(:microsecond, zone) |> Beamdash.Clock.precise(zone)

  def duration(%{call_us: c, return_us: r}) when is_integer(c) and is_integer(r),
    do: micros(r - c)

  def duration(_), do: ""

  def micros(us) when us < 1_000, do: "#{us} µs"
  def micros(us) when us < 1_000_000, do: "#{Float.round(us / 1_000, 1)} ms"
  def micros(us), do: "#{Float.round(us / 1_000_000, 2)} s"

  ## Numbers

  def number(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  def number(other), do: to_string(other)

  def bytes(n) when is_integer(n) and n >= 1_073_741_824,
    do: "#{Float.round(n / 1_073_741_824, 1)} GB"

  def bytes(n) when is_integer(n) and n >= 1_048_576, do: "#{Float.round(n / 1_048_576, 1)} MB"
  def bytes(n) when is_integer(n) and n >= 1024, do: "#{Float.round(n / 1024, 1)} KB"
  def bytes(n) when is_integer(n), do: "#{n} B"
  def bytes(other), do: to_string(other)

  ## Errors

  @doc "Human-readable message for errors from Target, Tracer and friends."
  def error(:not_connected), do: "Not connected."
  def error(:empty_node_name), do: "Enter a node name, e.g. foo@myhost."

  def error(:connect_failed),
    do:
      "Could not connect. Check the node name and cookie, and that both nodes use the same naming (-sname vs -name)."

  def error({:connect_failed, _reason}), do: "Could not connect to the pod. Try again."

  def error(:already_connecting),
    do: "A connection attempt is still finishing. Try again in a moment."

  def error(:not_distributed), do: "This VM is not running distribution."

  def error({:pod_not_found, node, namespace}),
    do: "No pod in namespace #{namespace} runs #{node}"

  # The names can be equal: a direct node and a pod never count as the same application.
  def error({:different_application, app, label, app}),
    do:
      "Connected to #{app}. #{label} also runs #{app}, but one is a direct node and the " <>
        "other a Kubernetes pod, so it is not added."

  def error({:different_application, app, label, other}),
    do: "Connected to #{app}. #{label} runs #{other}, so it is not added."

  def error({:image_lookup_failed, _reason}),
    do: "Could not read the pod's image, so its application is unknown. Try again."

  def error({:distribution_failed, reason}),
    do:
      "Could not start distribution here (is epmd running? try `epmd -daemon`): #{inspect(reason)}"

  def error({:distribution_mode_locked, _reason}),
    do:
      "This target needs the other short/long name mode, but beamdash itself was started as a named node (-sname/-name), so it can't switch automatically. Restart beamdash without -sname/-name, or with the mode this target needs."

  def error({:name_domain_conflict, target, mode, connected}) do
    {needs, others} =
      case mode do
        :longnames ->
          {"a fully qualified host name (long names)", "short host names"}

        :shortnames ->
          {"a short host name (short names)", "fully qualified host names (long names)"}
      end

    "#{target} uses #{needs}, but beamdash is still connected to " <>
      "#{Enum.map_join(connected, ", ", &to_string/1)}, which use #{others}. " <>
      "beamdash was started without its own distribution carrier, so it can only " <>
      "use one kind of node name at a time, and switching would drop those " <>
      "connections. Disconnect them first, or restart beamdash with `make run` " <>
      "to keep both kinds connected at once."
  end

  def error({:agent_load_failed, reason}),
    do: "Connected, but could not load the agent into the target: #{inspect(reason)}"

  def error({:agent_not_found, mod}),
    do: "The #{mod} module is missing from this build. Run `mix compile`."

  def error({:trace_failed, reason}), do: "Could not start the trace: #{inspect(reason)}"

  def error({:wildcard_not_allowed, mod}),
    do:
      "Every function of #{mod} cannot be traced at once: the tracing itself runs in it. Trace single functions instead."

  def error({:functions_traced, mod}),
    do: "Some functions of #{mod} are traced already. Stop them first to trace all of them."

  def error({:module_traced, mod}),
    do: "Every function of #{mod} is traced already."

  def error({:error, {:error, {:erpc, :timeout}}}),
    do:
      "The target did not answer in time. " <>
        "Raise the node call or trace call timeout in Settings if the node is slow."

  def error({:error, {:erpc, :noconnection}}), do: "Lost connection to the target."

  def error(:kubectl_not_found),
    do: "kubectl is not on PATH."

  def error({:kubeconfig_list_failed, reason}),
    do: "Could not list kubeconfig files: #{inspect(reason)}"

  def error({:pod_list_failed, reason}),
    do: "Could not list pods in that namespace: #{inspect(reason)}"

  def error({:container_list_failed, reason}),
    do: "Could not list the pod's containers: #{inspect(reason)}"

  def error({:binary_list_failed, reason}),
    do: "Could not list release binaries in the pod: #{inspect(reason)}"

  def error({:discovery_failed, reason}),
    do:
      "Could not read the node name and cookie from the pod (does this binary support `rpc`?): #{inspect(reason)}"

  def error({:port_forward_failed, reason}),
    do: "Could not open the kubectl port-forward: #{inspect(reason)}"

  def error({:epmd_discovery_failed, reason}),
    do: "Could not discover the node's distribution port via epmd: #{inspect(reason)}"

  # A connect that ran past its time limit and was killed (see @connect_timeout)
  def error(:connect_timeout), do: "The connect did not finish in time. Try again."

  def error({:docker_failed, {status, output}}) when is_integer(status) and is_binary(output),
    do: "docker failed (exit #{status}): #{output}"

  def error({:docker_failed, reason}), do: "docker failed: #{inspect(reason)}"

  def error({:docker_unreachable, container, address, reason}),
    do:
      "Could not reach #{container} at #{address} (#{reason}). On Linux the host can reach " <>
        "every container's IP; Docker Desktop on macOS keeps them inside its VM, so this " <>
        "connection does not work there."

  def error({:node_name_in_use, node}),
    do:
      "#{node} is already connected from something else with the same node name (another " <>
        "container, pod or direct connection). Disconnect that one first."

  def error(:tunnel_failed),
    do: "The kubectl port-forward to the pod stopped before the connection was made. Try again."

  def error({:bad_container_address, ip}),
    do: "The container's address #{ip} is not an IP address."

  def error({:already_connecting, node}),
    do: "#{node} is already being connected from another attempt."

  def error({:container_not_found, node}),
    do: "No running Docker container has the node #{node} in it."

  def error({:no_beam, container}),
    do: "No Erlang or Elixir node is running in the container #{container}."

  def error(:beam_not_distributed),
    do:
      "The node in this container was started without -name or -sname, so it can't be connected to."

  def error({:no_container_address, name}),
    do: "The container #{name} has no IP address on any network."

  def error(:cancelled), do: "The connection was cancelled by a disconnect."

  def error(other), do: inspect(other)
end
