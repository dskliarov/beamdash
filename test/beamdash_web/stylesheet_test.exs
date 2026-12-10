defmodule BeamdashWeb.StylesheetTest do
  # This module checks the order of a few rules in priv/static/assets/app.css
  # that the browser's cascade depends on. There is no CSS build step that
  # would catch these, and the failure is silent: the page still renders, a
  # button just looks wrong.
  use ExUnit.Case, async: true

  @css_path Path.expand("../../priv/static/assets/app.css", __DIR__)

  # The connection cards' close button is `class="icon-btn conn-disconnect"`.
  # `.conn-disconnect` and a bare `.icon-btn` rule have the same specificity,
  # so whichever comes later in the file wins. A bare `.icon-btn` rule after
  # `.conn-disconnect` overrides the button's padding and round red border,
  # and the 18 px button ends up an empty grey square (the Bench page's
  # icon-button styles did exactly that until they were scoped to
  # `.bench-page`).
  test "no bare .icon-btn rule comes after .conn-disconnect" do
    lines = @css_path |> File.read!() |> String.split("\n")

    disconnect = Enum.find_index(lines, &String.starts_with?(&1, ".conn-disconnect {"))
    assert disconnect, "the .conn-disconnect rule is missing from app.css"

    bare =
      for {line, i} <- Enum.with_index(lines),
          [selectors | _] = String.split(line, "{", parts: 2),
          String.contains?(line, "{"),
          selectors |> String.split(",") |> Enum.any?(&bare_icon_btn?/1),
          do: {i + 1, String.trim(line)}

    late = Enum.filter(bare, fn {line_no, _} -> line_no > disconnect + 1 end)

    assert late == [],
           "these bare .icon-btn rules come after .conn-disconnect (line #{disconnect + 1}) " <>
             "and override the connection cards' close button; scope them to their page: " <>
             inspect(late)
  end

  # `.icon-btn` on its own or with a pseudo-class (`.icon-btn:hover`), not
  # inside another selector (`.bench-page .icon-btn`).
  defp bare_icon_btn?(selector) do
    selector = String.trim(selector)
    selector == ".icon-btn" or String.starts_with?(selector, ".icon-btn:")
  end
end
