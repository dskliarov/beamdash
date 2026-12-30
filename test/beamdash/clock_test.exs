defmodule Beamdash.ClockTest do
  use ExUnit.Case, async: false
  alias Beamdash.{Clock, Format, Settings}

  # 12:00:00.123456 UTC on 1 July: Berlin is on summer time (UTC+2) that day
  @at DateTime.new!(~D[2026-07-01], ~T[12:00:00.123456], "Etc/UTC")

  setup do
    on_exit(fn ->
      # the config comes back first: the reset caches the computer's zone as
      # read at that moment, and later tests expect UTC
      System.delete_env("TZ")
      Application.put_env(:beamdash, :system_timezone, "Etc/UTC")
      Settings.reset_timezone()
    end)

    :ok
  end

  test "times are shown in the zone given, not UTC" do
    assert Clock.clock(@at, "Europe/Berlin") == "14:00:00"
    assert Clock.stamp(@at, "Europe/Berlin") == "2026-07-01 14:00:00"
    assert Clock.precise(@at, "Europe/Berlin") == "14:00:00.123"
    assert Clock.clock(@at, "Etc/UTC") == "12:00:00"
  end

  test "a date can change with the zone" do
    late = DateTime.new!(~D[2026-07-01], ~T[23:30:00], "Etc/UTC")
    assert Clock.stamp(late, "Asia/Tokyo") == "2026-07-02 08:30:00"
  end

  test "Unix times in milliseconds and microseconds convert the same way" do
    ms = DateTime.to_unix(@at, :millisecond)
    us = DateTime.to_unix(@at, :microsecond)

    assert Clock.from_unix(ms, :millisecond, "Europe/Berlin") |> Clock.clock("Europe/Berlin") ==
             "14:00:00"

    assert Format.time(us, "Europe/Berlin") == "14:00:00.123"
    assert Format.time(us, "Etc/UTC") == "12:00:00.123"
    assert Format.time(nil, "Etc/UTC") == ""
  end

  test "the settings list has link names too, such as Europe/Kiev, so the saved zone is always an option" do
    assert "Europe/Kiev" in Tzdata.zone_list()
    assert "Asia/Calcutta" in Tzdata.zone_list()
  end

  test "the label is UTC for UTC and the zone name otherwise" do
    assert Clock.label("Etc/UTC") == "UTC"
    assert Clock.label("Europe/Berlin") == "Europe/Berlin"
  end

  test "the timezone is saved, validated and can be reset" do
    assert :ok = Settings.put_timezone("Europe/Berlin")
    assert Settings.timezone() == "Europe/Berlin"

    Settings.reload()
    assert Settings.timezone() == "Europe/Berlin"

    assert {:error, :unknown_zone} = Settings.put_timezone("Mars/Olympus")
    assert Settings.timezone() == "Europe/Berlin"

    assert :ok = Settings.reset_timezone()
    assert Settings.timezone() == Settings.system_timezone()
  end

  test "the settings page saves a zone, refuses an unknown one, and resets" do
    {:ok, socket} =
      BeamdashWeb.SettingsLive.mount(
        %{},
        %{},
        Beamdash.Test.Fixture.with_conn(%Phoenix.LiveView.Socket{})
      )

    {:noreply, _} =
      BeamdashWeb.SettingsLive.handle_event("set_timezone", %{"timezone" => "Asia/Tokyo"}, socket)

    assert Settings.timezone() == "Asia/Tokyo"

    {:noreply, socket} =
      BeamdashWeb.SettingsLive.handle_event(
        "set_timezone",
        %{"timezone" => "Mars/Olympus"},
        socket
      )

    assert Settings.timezone() == "Asia/Tokyo"
    assert socket.assigns.timezone_error == "Unknown time zone Mars/Olympus."

    {:noreply, _} = BeamdashWeb.SettingsLive.handle_event("reset_timezone", %{}, socket)
    assert Settings.timezone() == Settings.system_timezone()
  end

  test "the computer's zone comes from TZ, and an unknown TZ is skipped" do
    Application.delete_env(:beamdash, :system_timezone)

    System.put_env("TZ", "Asia/Tokyo")
    assert Settings.system_timezone() == "Asia/Tokyo"

    System.put_env("TZ", ":Europe/Paris")
    assert Settings.system_timezone() == "Europe/Paris"

    System.put_env("TZ", "")
    assert Settings.system_timezone() == "Etc/UTC"

    System.put_env("TZ", "Not/AZone")
    assert is_binary(Settings.system_timezone())
    refute Settings.system_timezone() == "Not/AZone"
  end
end
