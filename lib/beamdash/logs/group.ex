defmodule Beamdash.Logs.Group do
  @moduledoc """
  Combines similar log lines. Two lines are similar when their level, source
  and message are equal once the variable parts (numbers, pids, ids,
  timestamps) are masked with `#`. A line joins the similar row among the
  `window/0` newest rows, and that row moves to the top.

  A row is `%{id, key, count, entry, first_at, ids}`: `entry` is the newest
  line, `ids` are the entry ids newest first, and `id` is `"g-<oldest id>"`
  so it stays stable while newer lines join.
  """

  @window 4

  @doc "How many of the newest rows a line can join."
  def window, do: @window

  # Applied in order; each mask only sees text the previous ones left alone.
  # A function, not an attribute: compiled regexes can't be escaped into
  # code on OTP 28 with Elixir < 1.19.
  defp masks do
    [
      {~r/\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})?/, nil},
      {~r/<\d+\.\d+\.\d+>/, nil},
      {~r/#Reference<[\d.]+>/, nil},
      {~r/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/, nil},
      {~r/\b[0-9a-fA-F]{8,}\b/, ~r/\d/},
      {~r/\d+(\.\d+)?/, nil}
    ]
  end

  @doc """
  The grouping key `{node, level, where, masked_message}` of an entry. The
  masking regexes are costly, so an entry stored with `with_key/1` returns
  the key it was given instead of masking its message again.
  """
  # Trusts the stored key: code that changes an entry's level, where, node or
  # first message line after `with_key/1` must store the key again.
  def key(%{group_key: key}), do: key

  def key(%{level: level, where: where, message: message} = entry) do
    masked =
      Enum.map_join(mask_spans(first_line(message)), fn
        {:text, s} -> s
        {:var, _} -> "#"
      end)

    {Map.get(entry, :node), level, where, masked}
  end

  @doc "Stores the entry's grouping key on it, once, when the entry arrives."
  def with_key(entry), do: Map.put(entry, :group_key, key(entry))

  # continuation lines join their entry without changing the row it is grouped in
  defp first_line(message), do: message |> String.split("\n", parts: 2) |> hd()

  @doc "Splits `message` into `{:text, s}` and `{:var, s}` (the masked parts) segments."
  def mask_spans(message) do
    Enum.reduce(masks(), [{:text, message}], fn mask, spans ->
      spans |> Enum.flat_map(&split_span(&1, mask)) |> merge_text()
    end)
  end

  defp split_span({:var, _} = span, _mask), do: [span]

  defp split_span({:text, text}, {regex, must_contain}) do
    # With captures included the pieces alternate text, match, text, ...
    regex
    |> Regex.split(text, include_captures: true)
    |> Enum.with_index()
    |> Enum.reject(fn {piece, _} -> piece == "" end)
    |> Enum.map(fn
      {piece, i} when rem(i, 2) == 1 ->
        if must_contain == nil or Regex.match?(must_contain, piece),
          do: {:var, piece},
          else: {:text, piece}

      {piece, _} ->
        {:text, piece}
    end)
  end

  defp merge_text(spans) do
    spans
    |> Enum.reduce([], fn
      {:text, b}, [{:text, a} | rest] -> [{:text, a <> b} | rest]
      span, acc -> [span | acc]
    end)
    |> Enum.reverse()
  end

  @doc "Groups entries (newest first) into rows (newest first)."
  def group(entries_newest_first) do
    entries_newest_first |> Enum.reverse() |> Enum.reduce([], &add(&2, &1))
  end

  @doc "Adds a newer entry on top of `rows`, joining a similar row among the newest `window/0`."
  def add(rows, entry) do
    key = key(entry)
    {newest, older} = Enum.split(rows, @window)

    case Enum.split_while(newest, &(&1.key != key)) do
      {before, [top | after_top]} ->
        [
          %{top | count: top.count + 1, entry: entry, ids: [entry.id | top.ids]}
          | before ++ after_top ++ older
        ]

      {_, []} ->
        [new_row(entry, key) | rows]
    end
  end

  # (the key is passed in: masking a message is the costly part)
  defp new_row(entry, key) do
    %{
      id: "g-#{entry.id}",
      key: key,
      count: 1,
      entry: entry,
      first_at: entry.at,
      ids: [entry.id]
    }
  end
end
