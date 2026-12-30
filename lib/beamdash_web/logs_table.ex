defmodule BeamdashWeb.LogsTable do
  @moduledoc """
  The Logs tab's presentational pieces (`BeamdashWeb.LogsLive`): the source
  bar (`source_bar/1`) and the table (`table/1`), the `.log` grid of the
  Trace page, one streamed item per row. A group row (`count > 1`) shows a
  `×N` badge and Expand / Show all like this / Copy / Download buttons;
  clicking it expands it into its original lines, with the masked parts
  (`Beamdash.Logs.Group.mask_spans/1`) marked, and a "+N newer" button
  while newer similar lines have joined it since. Clicking a single line (or
  one of an expanded group's lines) opens its full message and metadata.
  While a node is attached, a line's pid opens that process on the
  Processes tab.
  """
  use Phoenix.Component

  alias Beamdash.Format
  alias Beamdash.Logs.{Filter, Parse, Pretty}
  alias Beamdash.Target
  alias BeamdashWeb.TermView

  attr :info, :map, required: true, doc: "`Beamdash.Logs.info/1`"
  attr :node, :atom, default: nil
  attr :view, :atom, required: true, doc: ":live or :previous"
  attr :connected?, :boolean, default: false
  attr :loading?, :boolean, default: false

  @doc "Where the lines come from, the stream's state, and the Live / Previous container switch."
  def source_bar(assigns) do
    ~H"""
    <div class="active-traces logs-source">
      <div class="logs-source-switches">
        <div
          :if={@connected? and is_map(@info.kubectl)}
          class="seg"
          role="group"
          aria-label="Log source"
        >
          <button
            :for={
              {value, label} <- [
                {:combined, "Combined"},
                {:kubectl, "kubectl only"},
                {:node, "Node only"}
              ]
            }
            type="button"
            class={["seg-btn", @info.mode == value && "active"]}
            aria-pressed={to_string(@info.mode == value)}
            disabled={@loading?}
            phx-click="set_source"
            phx-value-source={value}
          >{label}</button>
        </div>
        <div
          :if={@info.mode != :node and (is_map(@info.kubectl) or @view == :previous)}
          class="seg"
          role="group"
          aria-label="Container"
        >
          <button
            :for={{value, label} <- [{"live", "Live"}, {"previous", "Previous container"}]}
            type="button"
            class={["seg-btn", Atom.to_string(@view) == value && "active"]}
            aria-pressed={to_string(Atom.to_string(@view) == value)}
            phx-click="view"
            phx-value-view={value}
          >
            {label}
          </button>
        </div>
      </div>
      <div class="logs-source-info">
        <.source info={@info} node={@node} />
        <span :if={@loading?} class="muted small" role="status">Changing log source…</span>
        <span :if={@info.status == :streaming} class="muted small">streaming</span>
        <span :if={match?({:ended, _}, @info.status)} class="muted small">
          {ended(@info.status)}
        </span>
        <button
          :if={match?({:ended, _}, @info.status)}
          type="button"
          class="secondary"
          phx-click="reconnect"
        >
          Reconnect
        </button>
      </div>
    </div>
    """
  end

  attr :info, :map, required: true
  attr :node, :atom, default: nil

  defp source(%{info: %{source: :kubectl}} = assigns) do
    ~H"""
    <span>
      kubectl logs <code>{kubectl_target(@info.kubectl)}</code>
      <span :if={@info.kubectl[:namespace]} class="muted small">
        in {@info.kubectl[:namespace]}
      </span><span :if={@info.level}>, then logger on <code>{@node}</code>, level
      <code>{@info.level}</code></span>
    </span>
    """
  end

  defp source(%{info: %{source: :direct}} = assigns) do
    ~H"""
    <span>
      logger on <code>{@node}</code><span :if={@info.level}>, level <code>{@info.level}</code></span>
    </span>
    """
  end

  defp source(assigns) do
    ~H"""
    <strong>Logs</strong>
    """
  end

  defp kubectl_target(%{pod: pod, container: c}) when is_binary(c) and c != "", do: "#{pod}/#{c}"
  defp kubectl_target(k), do: "#{k[:pod]}"

  defp ended({:ended, code}) when is_integer(code), do: "Stream ended (exit #{code})"
  defp ended({:ended, reason}), do: "Stream ended: #{Format.error(reason)}"

  attr :rows, :any, required: true, doc: "the `:rows` stream"
  attr :filter, :map, required: true, doc: "the parsed text filter, for highlighting"

  attr :node, :atom,
    default: nil,
    doc: "the attached node, when connected: pids link to its processes"

  attr :term_view, :atom, default: :pretty

  attr :origins, :map,
    default: nil,
    doc: "node colours, when lines from several nodes show: each row names its origin"

  attr :timezone, :string, required: true, doc: "the zone the times are shown in"

  def table(assigns) do
    ~H"""
    <div
      id="logs-table"
      class="log logs-table"
      role="table"
      aria-label="Log lines"
      tabindex="0"
      phx-hook="ColumnResize"
    >
      <div class="log-cols logs-cols log-head" role="row">
        <span role="columnheader" title={"Time (#{Beamdash.Clock.label(@timezone)})"}>Time ({Beamdash.Clock.label(
          @timezone
        )})<span
          class="logs-col-grip"
          data-col="0"
          aria-hidden="true"
        ></span></span>
        <span role="columnheader">Level<span class="logs-col-grip" data-col="1" aria-hidden="true"></span></span>
        <span role="columnheader">Process<span class="logs-col-grip" data-col="2" aria-hidden="true"></span></span>
        <span role="columnheader">Where<span class="logs-col-grip" data-col="3" aria-hidden="true"></span></span>
        <span role="columnheader">Message</span>
        <span role="columnheader"><span class="sr-only">Actions</span></span>
      </div>
      <div id="logs-rows" phx-update="stream" phx-hook="LogsScroll" role="rowgroup">
        <div
          :for={{dom_id, row} <- @rows}
          id={dom_id}
          class={["log-item", (row.expanded? or open?(row)) && "open"]}
        >
          <div
            class={["log-cols logs-cols log-row", level_class(row.entry.level)]}
            role="row"
            tabindex="0"
            aria-expanded={to_string(row.expanded? or open?(row))}
            phx-click={if row.count > 1, do: "toggle_row", else: "toggle_entry"}
            phx-keydown={if row.count > 1, do: "toggle_row", else: "toggle_entry"}
            phx-key="Enter"
            phx-value-id={if row.count > 1, do: row.id, else: row.entry.id}
            phx-value-row={row.id}
            phx-value-entry={row.entry.id}
            title={row_title(row)}
          >
            <span class="mono" role="cell" title={first_at(row, @timezone)}>
              {time(row.entry.at, @timezone)}
            </span>
            <span role="cell"><.level level={row.entry.level} /></span>
            <span class="mono" role="cell"><.pid pid={row.entry.pid} node={@node} /></span>
            <span class="mono" role="cell">{row.entry.where}</span>
            <span class="logs-msg" role="cell" title={row.entry.message}>
              {highlighted(first_line(row.entry.message), @filter)}
            </span>
            <.origin :if={@origins} node={row.entry.node} colors={@origins} />
            <span class="logs-actions" role="cell">
              <%= if row.count > 1 do %>
                <span class="count-badge" title={"#{row.count} similar lines"}>×{row.count}</span>
                <button
                  type="button"
                  class="secondary small-btn"
                  phx-click="toggle_row"
                  phx-value-id={row.id}
                  phx-value-entry={row.entry.id}
                  aria-expanded={to_string(row.expanded?)}
                >
                  {if row.expanded?, do: "Collapse", else: "Expand"}
                </button>
                <button
                  :if={row.expanded? and row.newer > 0}
                  type="button"
                  class="small-btn"
                  phx-click="refresh_row"
                  phx-value-id={row.id}
                  phx-value-entry={row.entry.id}
                  title="List the newer lines too"
                >
                  +{row.newer} newer — refresh
                </button>
                <button
                  type="button"
                  class="secondary small-btn"
                  phx-click="like"
                  phx-value-id={row.id}
                  phx-value-entry={row.entry.id}
                >
                  Show all like this
                </button>
                <button
                  type="button"
                  class="secondary small-btn"
                  phx-click="export"
                  phx-value-id={row.id}
                  phx-value-entry={row.entry.id}
                  phx-value-mode="copy"
                  title="Copy these lines"
                >
                  Copy
                </button>
                <button
                  type="button"
                  class="secondary small-btn"
                  phx-click="export"
                  phx-value-id={row.id}
                  phx-value-entry={row.entry.id}
                  phx-value-mode="download"
                  title="Download these lines"
                  aria-label="Download these lines"
                >
                  ⤓
                </button>
              <% end %>
            </span>
          </div>
          <.details
            :if={row.count == 1 and open?(row)}
            timezone={@timezone}
            entry={row.entry}
            node={@node}
            term_view={@term_view}
          />
          <div :if={row.expanded?} class="logs-lines" role="rowgroup">
            <div :for={{e, spans} <- row.lines} class={["logs-line", e.id in row.open && "open"]}>
              <div
                class={["log-cols logs-cols log-row", level_class(e.level)]}
                role="row"
                tabindex="0"
                aria-expanded={to_string(e.id in row.open)}
                phx-click="toggle_entry"
                phx-keydown="toggle_entry"
                phx-key="Enter"
                phx-value-id={e.id}
                phx-value-row={row.id}
              >
                <span class="mono" role="cell">
                  {time(e.at, @timezone)}
                </span>
                <span role="cell"><.level level={e.level} /></span>
                <span class="mono" role="cell"><.pid pid={e.pid} node={@node} /></span>
                <span class="mono" role="cell">{e.where}</span>
                <span class="logs-line-msg" role="cell">{masked(spans)}</span>
                <.origin :if={@origins} node={e.node} colors={@origins} />
                <span role="cell"></span>
              </div>
              <.details
                :if={e.id in row.open}
                timezone={@timezone}
                entry={e}
                node={@node}
                term_view={@term_view}
              />
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # the first six nodes have fixed colours in the stylesheet; later ones get a hue
  @doc false
  def origin_class(index) when is_integer(index) and index < 6, do: "origin-#{index}"
  def origin_class(_index), do: nil

  @doc false
  def origin_style(index) when is_integer(index) and index >= 6,
    do: "--origin: hsl(#{rem(index * 137, 360)}, 55%, 45%)"

  def origin_style(_index), do: nil

  attr :node, :atom, default: nil
  attr :colors, :map, required: true

  defp origin(assigns) do
    ~H"""
    <span
      class={["logs-origin", origin_class(@colors[@node])]}
      style={origin_style(@colors[@node])}
      title="The node this line came from"
    >
      {if @node, do: Atom.to_string(@node), else: "not connected"}
    </span>
    """
  end

  attr :entry, :map, required: true
  attr :node, :atom, default: nil
  attr :term_view, :atom, default: :pretty

  @json_time_keys ~w(time timestamp @timestamp ts)

  attr :timezone, :string, required: true

  defp details(assigns) do
    json_rows = json_rows(assigns.entry.message)
    # the line's own JSON fields are listed above, so the props below would repeat them
    own_json? = assigns.entry.json_line? and is_list(json_rows)
    json_time? = own_json? and Enum.any?(@json_time_keys, &List.keymember?(json_rows, &1, 0))
    pairs = Pretty.fields(assigns.entry.message)

    assigns =
      assign(assigns,
        json_rows: json_rows,
        props?: not own_json?,
        time?: not json_time?,
        pairs: pairs,
        pair_map: Map.new(pairs),
        plain_pairs: if(json_rows == nil, do: pairs, else: []),
        tree_value: if(json_rows, do: Jason.decode!(assigns.entry.message)),
        struct_rows:
          for(
            {key, value, true} <- json_rows || [],
            fields = Pretty.fields(value),
            fields != [],
            into: %{},
            do: {key, fields}
          )
      )

    ~H"""
    <div class="detail log-detail" role="region">
      <form phx-submit="field_filter" class="logs-field-form">
        <TermView.view_switch view={@term_view} />
        <%= cond do %>
          <% @term_view == :raw -> %>
            <pre>{@entry.message}</pre>
          <% @term_view == :tree and @json_rows -> %>
            <TermView.term value={@tree_value} syntax={:elixir} view={:tree} />
          <% @json_rows -> %>
            <table class="logs-json" aria-label="JSON message fields">
              <tbody>
                <tr :for={{key, value, string?} <- @json_rows}>
                  <th scope="row">
                    <.field_pick
                      :if={Map.has_key?(@pair_map, key)}
                      name={key}
                      value={@pair_map[key]}
                    />
                    <span :if={!Map.has_key?(@pair_map, key)}>{key}</span>
                  </th>
                  <td>
                    <.json_cell key={key} value={value} string?={string?} node={@node} />
                    <table
                      :if={Map.has_key?(@struct_rows, key)}
                      class="logs-json logs-struct"
                      aria-label={"Fields in #{key}"}
                    >
                      <tbody>
                        <tr :for={{k, v} <- @struct_rows[key]}>
                          <th scope="row"><.field_pick name={k} value={v} /></th>
                          <td class="mono">{v}</td>
                        </tr>
                      </tbody>
                    </table>
                  </td>
                </tr>
              </tbody>
            </table>
            <p :if={@json_rows == []} class="muted small">Empty JSON object or array.</p>
            <details class="logs-json-original">
              <summary>Original message</summary><pre>{@entry.message}</pre>
            </details>
          <% true -> %>
            <TermView.text segments={Pretty.segments(@entry.message)} />
            <p :if={@term_view == :tree} class="muted small">
              Tree needs a JSON message. Showing Pretty.
            </p>
            <table
              :if={@plain_pairs != []}
              class="logs-json logs-struct"
              aria-label="Fields in this message"
            >
              <tbody>
                <tr :for={{key, value} <- @plain_pairs}>
                  <th scope="row"><.field_pick name={key} value={value} /></th>
                  <td class="mono">{value}</td>
                </tr>
              </tbody>
            </table>
        <% end %>
        <table class="props">
          <tr :if={@time?}>
            <th>time</th>
            <td class="mono">
              {if @entry.at,
                do: DateTime.to_iso8601(Beamdash.Clock.in_zone(@entry.at, @timezone)),
                else: "—"}
            </td>
          </tr>
          <tr :if={@props? and @entry.level}>
            <th>level</th>
            <td><.level level={@entry.level} /></td>
          </tr>
          <tr :if={@props? and @entry.pid}>
            <th>pid</th>
            <td class="mono"><.pid pid={@entry.pid} node={@node} /></td>
          </tr>
          <tr :if={@props? and @entry.where}>
            <th>where</th>
            <td class="mono">{@entry.where} <.where_links where={@entry.where} /></td>
          </tr>
          <tr :for={{k, v} <- if(@props?, do: @entry.meta, else: [])}>
            <th>{k}</th>
            <td class="mono"><pre>{v}</pre></td>
          </tr>
        </table>
        <button :if={@pairs != []} type="submit" class="secondary small-btn">
          Filter by checked fields
        </button>
      </form>
    </div>
    """
  end

  attr :name, :string, required: true
  attr :value, :string, required: true

  defp field_pick(assigns) do
    ~H"""
    <label class="field-pick">
      <input type="checkbox" name="pairs[]" value={"#{@name}=#{@value}"} />
      {@name}
    </label>
    """
  end

  defp pretty_message(message) do
    {:safe, Enum.map(Pretty.segments(message), fn {_kind, text} -> escape(text) end)}
  end

  defp json_rows(message) when is_binary(message) and byte_size(message) <= 262_144 do
    case Jason.decode(message) do
      {:ok, value} when is_map(value) ->
        value
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {key, val} -> {key, json_value(val), is_binary(val)} end)

      {:ok, value} when is_list(value) ->
        value
        |> Enum.with_index()
        |> Enum.map(fn {val, index} -> {"[#{index}]", json_value(val), is_binary(val)} end)

      # a bare number, string, true or null is text, not JSON fields
      _ ->
        nil
    end
  end

  defp json_rows(_), do: nil
  defp json_value(value) when is_binary(value), do: value
  defp json_value(value), do: Jason.encode!(value, pretty: true)

  attr :where, :string, required: true

  # Source, and Trace / Profile for the function, when `where` names a module
  defp where_links(assigns) do
    assigns = assign(assigns, :target, where_target(assigns.where))

    ~H"""
    <span :if={@target} class="where-links">
      <.link navigate={"/modules?" <> URI.encode_query(%{module: @target.module})}>Source</.link>
      <.link navigate={"/trace?" <> @target.query}>Trace</.link>
      <.link navigate={"/profile?" <> @target.query}>Profile</.link>
    </span>
    """
  end

  # `Mod:fun/arity` (node logger) or a bare module name (a JSON line's `where`)
  defp where_target(where) do
    {mod, query} =
      case Regex.run(~r/^([\w.]+):([^\s:\/]+)\/(\d+)$/, where) do
        [_, mod, fun, arity] -> {mod, %{mod: module_name(mod), fun: fun, arity: arity}}
        nil -> {module_part(where), %{mod: module_name(module_part(where))}}
      end

    if Regex.match?(~r/^[\w.]+$/, mod),
      do: %{module: module_name(mod), query: URI.encode_query(query)}
  end

  # a function name the MFA pattern does not cover (compiler-generated closures) still names its module
  defp module_part(where), do: where |> String.split(":", parts: 2) |> hd()

  # the Elixir alias is printed without its "Elixir." prefix
  defp module_name("Elixir." <> _ = name), do: name
  defp module_name(<<c, _::binary>> = name) when c in ?A..?Z, do: "Elixir." <> name
  defp module_name(name), do: name

  attr :pid, :string, default: nil
  attr :node, :atom, default: nil

  # A pid opens the process on the Processes tab while a node is attached
  defp pid(assigns) do
    assigns = assign(assigns, :href, process_href(assigns.pid, assigns.node))

    ~H"""
    <.link :if={@href} navigate={@href} class="proc-link" title="Open this process">{@pid}</.link><span :if={
      !@href
    }>{@pid}</span>
    """
  end

  # Pids from the logger handler are printed as this node sees them
  # ("<25518.86.0>"); pids in text lines as the target printed them
  # ("<0.86.0>", "#PID<0.86.0>"), which localize_pid/2 rewrites.
  defp process_href(pid, node) when is_binary(pid) and node != nil do
    bare = String.replace_prefix(pid, "#PID", "")

    if Regex.match?(~r/^<\d+\.\d+\.\d+>$/, bare),
      do: "/processes?pid=" <> URI.encode_www_form(Target.localize_pid(bare, node))
  end

  defp process_href(_pid, _node), do: nil

  # the keys Beamdash.Logs.Parse reads as level, where and message
  @level_keys ~w(level severity lvl log.level)
  @where_keys ~w(mfa module logger where)
  @message_keys ~w(text msg message)

  defp json_cell(%{key: key, value: value} = assigns) when key in @level_keys do
    assigns = assign(assigns, :level, Parse.level_atom(value))

    ~H"""
    <%= if @level do %>
      <.level level={@level} />
    <% else %>
      <pre>{@value}</pre>
    <% end %>
    """
  end

  defp json_cell(%{key: "pid"} = assigns), do: ~H|<.pid pid={@value} node={@node} />|

  defp json_cell(%{key: key, string?: true} = assigns) when key in @where_keys do
    ~H"""
    <pre>{@value}</pre>
    <.where_links where={@value} />
    """
  end

  defp json_cell(%{key: key, value: value} = assigns) when key in @message_keys do
    assigns = assign(assigns, :segments, pretty_message(value))
    ~H|<pre>{@segments}</pre>|
  end

  defp json_cell(assigns), do: ~H|<pre>{@value}</pre>|

  attr :level, :atom, default: nil

  defp level(assigns) do
    ~H"""
    <span :if={@level} class={"lvl lvl-#{@level}"}>{@level}</span>
    """
  end

  # The message with the filter's terms in <mark>. Built as iodata (a HEEx
  # :for would add whitespace inside the text); every segment of log text
  # goes through Phoenix.HTML.html_escape/1, only the tags are literal.
  defp highlighted(text, filter) do
    {:safe,
     Enum.map(Filter.highlight(text, filter), fn
       {:mark, s} -> ["<mark>", escape(s), "</mark>"]
       {:text, s} -> escape(s)
     end)}
  end

  # a message's spans (`Group.mask_spans/1`, worked out when the group was
  # expanded) with the variable parts (what grouping masks) marked
  defp masked(spans) do
    {:safe,
     Enum.map(spans, fn
       {:var, s} -> [~s(<span class="var">), escape(s), "</span>"]
       {:text, s} -> escape(s)
     end)}
  end

  defp escape(text) do
    {:safe, iodata} = Phoenix.HTML.html_escape(text)
    iodata
  end

  defp open?(row), do: row.entry.id in row.open

  defp row_title(%{count: n, expanded?: true}) when n > 1, do: "Collapse"
  defp row_title(%{count: n}) when n > 1, do: "Show the #{n} lines"
  defp row_title(_row), do: "Show details"

  defp first_at(%{count: n, first_at: at}, zone) when n > 1 and at != nil,
    do: "first at #{time(at, zone)}"

  defp first_at(_row, _zone), do: nil

  defp first_line(message) do
    case String.split(message, "\n", parts: 2) do
      [line, _rest] -> line <> " …"
      [line] -> line
    end
  end

  # error and above share one colour
  defp level_class(level) when level in [:emergency, :alert, :critical, :error],
    do: "lvl-row-error"

  defp level_class(_level), do: nil

  @doc "`HH:MM:SS.mmm` in `zone`, or `—` without a time."
  def time(nil, _zone), do: "—"

  def time(%DateTime{} = at, zone) do
    %{hour: h, minute: m, second: s, microsecond: {us, _}} = Beamdash.Clock.in_zone(at, zone)
    "#{pad(h, 2)}:#{pad(m, 2)}:#{pad(s, 2)}.#{pad(div(us, 1000), 3)}"
  end

  defp pad(n, width), do: n |> Integer.to_string() |> String.pad_leading(width, "0")
end
