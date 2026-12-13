defmodule Beamdash.Clock do
  @moduledoc """
  Timestamps as the user sees them: converted from UTC into a time zone
  (the one from `Beamdash.Settings.timezone/0`, by default the computer's).

  Stored and exported times stay UTC. Only the display converts.

  Every function takes the zone as an argument. In a template pass
  `@timezone` (set by `BeamdashWeb.Syntax` on every page), so LiveView
  re-renders the time when the setting changes.
  """

  @doc "A `DateTime` moved into `zone`."
  def in_zone(%DateTime{} = at, zone), do: DateTime.shift_zone!(at, zone)

  @doc "A Unix time (`unit` is `:millisecond` or `:microsecond`) as a `DateTime` in `zone`."
  def from_unix(unix, unit, zone) when is_integer(unix),
    do: unix |> DateTime.from_unix!(unit) |> in_zone(zone)

  @doc "`HH:MM:SS`."
  def clock(%DateTime{} = at, zone), do: at |> in_zone(zone) |> Calendar.strftime("%H:%M:%S")

  @doc "`YYYY-MM-DD HH:MM:SS`."
  def stamp(%DateTime{} = at, zone),
    do: at |> in_zone(zone) |> Calendar.strftime("%Y-%m-%d %H:%M:%S")

  @doc "`HH:MM:SS.mmm`, for a `DateTime`."
  def precise(%DateTime{} = at, zone) do
    at
    |> in_zone(zone)
    |> DateTime.to_time()
    |> Time.truncate(:millisecond)
    |> Time.to_string()
  end

  @doc "The zone's name for a label: `UTC` for `Etc/UTC`, otherwise the IANA name."
  def label("Etc/UTC"), do: "UTC"
  def label(zone), do: zone
end
