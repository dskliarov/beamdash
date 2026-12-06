defmodule BeamdashWeb.BenchController do
  @moduledoc """
  The Bench page is a tab of the Console page now. An old /bench link goes to that tab.
  """
  use Phoenix.Controller, formats: []

  def index(conn, _params), do: redirect(conn, to: "/console?view=bench")
end
