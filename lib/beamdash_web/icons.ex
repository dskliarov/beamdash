defmodule BeamdashWeb.Icons do
  @moduledoc """
  Inline SVG icons marking a process's OTP behaviour, drawn from Lucide
  (https://lucide.dev, ISC licence). Each kind has its own shape as well as
  its own colour, so they tell apart without colour too.
  """
  use Phoenix.Component

  @marked [:gen_server, :gen_statem, :supervisor]

  @doc "The kinds of process that get an icon, in legend order."
  def marked_kinds, do: @marked

  attr :kind, :atom, required: true

  @doc "The icon for a process of `kind`, or nothing if that kind is not marked."
  def kind(%{kind: :gen_server} = assigns), do: gen_server(assigns)
  def kind(%{kind: :gen_statem} = assigns), do: gen_statem(assigns)
  def kind(%{kind: :supervisor} = assigns), do: supervisor(assigns)
  def kind(assigns), do: ~H""

  attr :rest, :global

  @doc "Marks a process that runs the gen_server behaviour."
  def gen_server(assigns) do
    ~H"""
    <svg
      class="kind-icon icon-gen-server"
      viewBox="0 0 24 24"
      width="14"
      height="14"
      role="img"
      aria-label="gen_server"
      {@rest}
    >
      <title>gen_server</title>
      <rect width="20" height="8" x="2" y="2" rx="2" ry="2" />
      <rect width="20" height="8" x="2" y="14" rx="2" ry="2" />
      <line x1="6" x2="6.01" y1="6" y2="6" />
      <line x1="6" x2="6.01" y1="18" y2="18" />
    </svg>
    """
  end

  attr :rest, :global

  @doc "Marks a process that runs the gen_statem behaviour (Erlang or Elixir)."
  def gen_statem(assigns) do
    ~H"""
    <svg
      class="kind-icon icon-gen-statem"
      viewBox="0 0 24 24"
      width="14"
      height="14"
      role="img"
      aria-label="gen_statem"
      {@rest}
    >
      <title>gen_statem</title>
      <rect width="8" height="8" x="3" y="3" rx="2" />
      <path d="M7 11v4a2 2 0 0 0 2 2h4" />
      <rect width="8" height="8" x="13" y="13" rx="2" />
    </svg>
    """
  end

  attr :rest, :global

  @doc "Marks a supervisor (including supervisor_bridge and DynamicSupervisor)."
  def supervisor(assigns) do
    ~H"""
    <svg
      class="kind-icon icon-supervisor"
      viewBox="0 0 24 24"
      width="14"
      height="14"
      role="img"
      aria-label="supervisor"
      {@rest}
    >
      <title>supervisor</title>
      <rect x="16" y="16" width="6" height="6" rx="1" />
      <rect x="2" y="16" width="6" height="6" rx="1" />
      <rect x="9" y="2" width="6" height="6" rx="1" />
      <path d="M5 16v-3a1 1 0 0 1 1-1h12a1 1 0 0 1 1 1v3" />
      <path d="M12 12V8" />
    </svg>
    """
  end
end
