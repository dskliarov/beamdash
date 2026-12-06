defmodule BeamdashWeb.BenchController do
  @moduledoc """
  The Bench page is a tab of the Console page now. An old /bench link goes there.
  """
  use Phoenix.Controller, formats: []

  def index(conn, _params), do: redirect(conn, to: "/console")
end
