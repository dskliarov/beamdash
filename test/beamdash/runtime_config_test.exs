defmodule Beamdash.RuntimeConfigTest do
  use ExUnit.Case, async: false

  @env_vars ~w(BEAMDASH_STORE_FILE BEAMDASH_CONFIG_DIR)

  setup do
    previous = Map.new(@env_vars, &{&1, System.get_env(&1)})
    Enum.each(@env_vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  defp beamdash_config do
    "config/runtime.exs"
    |> Config.Reader.read!(env: :test)
    |> Keyword.fetch!(:beamdash)
  end

  test "sets no store or config paths when the variables are unset" do
    config = beamdash_config()

    refute Keyword.has_key?(config, :store_file)
    refute Keyword.has_key?(config, :settings_file)
    refute Keyword.has_key?(config, :last_connection_file)
    refute Keyword.has_key?(config, :plugins_dir)
  end

  test "BEAMDASH_STORE_FILE sets the event store file" do
    System.put_env("BEAMDASH_STORE_FILE", "/tmp/run-a/store.db")

    assert beamdash_config()[:store_file] == "/tmp/run-a/store.db"
  end

  test "BEAMDASH_CONFIG_DIR places settings, last connection and plugins under it" do
    System.put_env("BEAMDASH_CONFIG_DIR", "/tmp/run-a")
    config = beamdash_config()

    assert config[:settings_file] == "/tmp/run-a/settings.json"
    assert config[:last_connection_file] == "/tmp/run-a/last_connection.json"
    assert config[:plugins_dir] == "/tmp/run-a/plugins"
  end
end
