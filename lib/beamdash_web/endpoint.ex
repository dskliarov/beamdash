defmodule BeamdashWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :beamdash

  @session_options [
    store: :cookie,
    key: "_beamdash_key",
    signing_salt: "beamdash-session",
    same_site: "Lax"
  ]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]]

  # gzip: serves each file's committed `.gz` copy (see test/beamdash/static_assets_test.exs).
  # Off in dev, where the copies can lag an edit and the source must show at once.
  plug Plug.Static,
    at: "/assets",
    from: {:beamdash, "priv/static/assets"},
    gzip: Mix.env() != :dev

  plug Plug.Static, at: "/deps/phoenix", from: {:phoenix, "priv/static"}, only: ~w(phoenix.js)

  plug Plug.Static,
    at: "/deps/phoenix_live_view",
    from: {:phoenix_live_view, "priv/static"},
    only: ~w(phoenix_live_view.js)

  plug Plug.RequestId

  # also the POST /reports limit; parsing runs before the router
  plug Plug.Parsers,
    parsers: [
      :urlencoded,
      {:multipart, length: 256 * 1024, file_length: 256 * 1024},
      :json
    ],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library(),
    length: 256 * 1024

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug BeamdashWeb.Router
end
