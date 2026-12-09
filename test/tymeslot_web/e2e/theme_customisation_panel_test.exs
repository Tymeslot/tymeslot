defmodule TymeslotWeb.E2E.ThemeCustomisationPanelTest do
  @moduledoc """
  Regression test for the theme customisation panel losing every selection.

  LiveView's client reads a `<button>`'s native `value` IDL property and
  overwrites `phx-value-value` with it before the click payload is sent (the
  same gotcha documented above `schedule_chip/1` in `availability_section.ex`
  and `locale_tag/1` in `locale_setting.ex`). The customisation panel's choice
  buttons used to carry `phx-value-value`, so every palette scheme, gradient,
  solid colour, image and video preset click sent `"value":""` and nothing
  the user picked was ever saved. `LiveViewTest`'s `render_click/1` reads
  `phx-value-*` directly from the element and never reproduces the bug, so
  this drives a real browser instead.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.TestHelpers.Eventually

  alias Tymeslot.Profiles
  alias Tymeslot.ThemeCustomizations

  @moduletag :e2e
  @moduletag :themes
  @moduletag sync: :browser

  test "picking a palette scheme and a background preset persists both", %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)
    profile = Profiles.get_profile(user.id)

    conn
    |> visit("/dashboard/pages/customize/1")
    |> wait_for_live()
    |> click(
      "button[phx-click='theme:set_option'][phx-value-option='palette'][phx-value-field='scheme']",
      "Sunset Glow"
    )

    eventually(
      fn ->
        assert match?(
                 %{settings: %{"color_scheme" => "sunset"}},
                 ThemeCustomizations.get_by_profile_and_theme(profile.id, "1")
               )
      end,
      timeout: 3000
    )

    conn
    |> click("button[phx-click='theme:set_browsing_type'][phx-value-type='gradient']")
    |> click(
      "button[phx-click='theme:set_option'][phx-value-option='background'][phx-value-field='gradient']",
      "Forest"
    )

    eventually(
      fn ->
        assert match?(
                 %{
                   settings: %{
                     "background_type" => "gradient",
                     "background_value" => "gradient_4"
                   }
                 },
                 ThemeCustomizations.get_by_profile_and_theme(profile.id, "1")
               )
      end,
      timeout: 3000
    )
  end
end
