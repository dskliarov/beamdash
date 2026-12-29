defmodule Beamdash.MixProject do
  use Mix.Project

  def project do
    [
      app: :beamdash,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application do
    [
      mod: {Beamdash.Application, []},
      # tools: its tprof is loaded onto nodes whose release leaves tools out
      extra_applications: [:logger, :runtime_tools, :inets, :ssl, :tools]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # No Node.js build is needed to run: CodeMirror is vendored, and Phoenix
  # and LiveView JS are served from deps (see BeamdashWeb.Endpoint).
  defp deps do
    [
      {:phoenix, "~> 1.7"},
      {:phoenix_live_view, "~> 1.0"},
      {:phoenix_html, "~> 4.4"},
      {:bandit, "~> 1.14 and >= 1.14.1"},
      {:jason, "~> 1.4"},
      {:earmark_parser, "~> 1.4"},
      {:kino, "~> 0.19"},
      {:kino_vega_lite, "~> 0.1"},
      {:vega_lite, "~> 0.1"},
      # loaded into the target for the Memory page (unless it has its own)
      {:recon, "~> 2.5"},
      # Insights (anomalies, groups, forecasts, message graph) and the local
      # suggestion model; the default binary backend, no compiler needed
      {:nx, "~> 1.0"},
      {:scholar, "~> 0.5"},
      # the event store: snapshots, anomalies, logs and AI analyses, with retention
      {:exqlite, "~> 0.43"},
      {:postgrex, "~> 0.23.1"},
      # the time zone database for the Settings timezone (DateTime.shift_zone/2)
      {:tzdata, "~> 1.2"}
    ]
  end

  defp aliases do
    [setup: ["deps.get", "compile"]]
  end
end
