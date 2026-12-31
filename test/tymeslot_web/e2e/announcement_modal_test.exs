defmodule TymeslotWeb.E2E.AnnouncementModalTest do
  @moduledoc """
  Walking the feature announcements by keyboard. Each step's buttons differ and
  Back is disabled on the first, so only a browser can tell whether the button
  that was pressed still holds the focus afterwards.
  """

  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.AnnouncementsMidCtaTestCatalog

  @moduletag :e2e
  @moduletag :notifications
  @moduletag sync: :browser
  @moduletag app_config: [tymeslot: [announcement_catalogs: [AnnouncementsMidCtaTestCatalog]]]

  @next "#announcement-modal-next"
  @back "#announcement-modal button[phx-click='back']"
  @indicator "#announcement-modal [data-test='step-indicator']"

  test "Back to the first announcement leaves the focus on Next, which advances again",
       %{conn: conn} do
    {conn, _user} = log_in_via_browser(conn, %{inserted_at: ~N[2025-12-01 00:00:00]})

    conn
    |> assert_has(@indicator, text: "1 / 3")
    |> press(@next, "Enter")
    |> assert_has(@indicator, text: "2 / 3")
    # This one has a further button before Next.
    |> assert_has("#{@next}:focus")
    |> press_key("Enter")
    |> assert_has(@indicator, text: "3 / 3")
    |> assert_has("#{@next}:focus")
    |> press(@back, "Enter")
    |> assert_has(@indicator, text: "2 / 3")
    # Still on Back, for whoever is going back further.
    |> assert_has("#{@back}:focus")
    |> press_key("Enter")
    |> assert_has(@indicator, text: "1 / 3")
    |> assert_has("#{@next}:focus")
    |> press_key("Enter")
    |> assert_has(@indicator, text: "2 / 3")
  end
end
