defmodule Beamdash.StaticAssetsTest do
  # Plug.Static (gzip: true) serves a file's committed `.gz` copy without checking
  # it against the source, so a stale copy would ship old code. These tests fail
  # until `.gz` copies are regenerated after any CSS or JS change:
  #
  #     cd priv/static/assets && for f in $(find . -name '*.css' -o -name '*.js'); do gzip -9 -n -c "$f" > "$f.gz"; done
  use ExUnit.Case, async: true
  import Plug.Conn
  import Phoenix.ConnTest

  @endpoint BeamdashWeb.Endpoint

  @assets Path.join(Application.app_dir(:beamdash, "priv/static"), "assets")

  defp sources do
    Path.wildcard(Path.join(@assets, "**/*.{css,js}"))
  end

  test "every CSS and JS asset has a .gz copy" do
    missing = Enum.reject(sources(), &File.exists?(&1 <> ".gz"))

    assert missing == [],
           "missing .gz copies: #{inspect(Enum.map(missing, &Path.relative_to(&1, @assets)))}"
  end

  test "every .gz copy has a source file, so no orphan is served" do
    orphans =
      for gz <- Path.wildcard(Path.join(@assets, "**/*.{css,js}.gz")),
          not File.exists?(String.replace_suffix(gz, ".gz", "")),
          do: Path.relative_to(gz, @assets)

    assert orphans == [], "orphan .gz copies (delete them): #{inspect(orphans)}"
  end

  test "every .gz copy decompresses to exactly its source" do
    stale =
      for source <- sources(),
          gz = source <> ".gz",
          File.exists?(gz),
          :zlib.gunzip(File.read!(gz)) != File.read!(source) do
        Path.relative_to(source, @assets)
      end

    assert stale == [], "stale .gz copies (regenerate them): #{inspect(stale)}"
  end

  test "a client that accepts gzip gets the committed copy, with its encoding" do
    conn = build_conn() |> put_req_header("accept-encoding", "gzip") |> get("/assets/app.css")

    assert conn.status == 200
    assert get_resp_header(conn, "content-encoding") == ["gzip"]
    assert get_resp_header(conn, "vary") == ["Accept-Encoding"]
    assert :zlib.gunzip(conn.resp_body) == File.read!(Path.join(@assets, "app.css"))
  end

  test "a client without gzip support gets the plain file" do
    conn = build_conn() |> get("/assets/app.css")

    assert conn.status == 200
    assert get_resp_header(conn, "content-encoding") == []
    assert conn.resp_body == File.read!(Path.join(@assets, "app.css"))
  end
end
