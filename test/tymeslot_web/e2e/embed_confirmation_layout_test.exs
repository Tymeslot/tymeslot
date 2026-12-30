defmodule TymeslotWeb.E2E.EmbedConfirmationLayoutTest do
  @moduledoc """
  Guards the embedded Rhythm confirmation ticket, whose entries share flex
  lines and wrap as the card narrows.

  An in-person type with no venue shows the "address arranged after booking"
  note in the location entry. That entry must wrap below Date, Time and Host
  once the width runs out: kept beside them, it would have its label cut off
  by the ticket body, which clips its overflow.

  The page is marked embedded with `BookerSteps.mark_embedded/1`, as
  `EmbedSizesMatrixTest` does for the other steps.
  """
  use TymeslotWeb.BrowserCase, async: false

  import TymeslotWeb.E2E.BookerLayoutAssertions
  import TymeslotWeb.E2E.BookerSteps

  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Profiles

  @moduletag :e2e
  @moduletag :scheduling
  @moduletag sync: :browser

  @height 800

  test "embedded rhythm confirmation keeps an arranged location entry unclipped",
       %{conn: conn} do
    {profile, slug} = create_user_with_arranged_location()

    conn =
      conn
      |> resize_window(1000, @height)
      |> visit("/#{profile.username}/#{slug}?theme=2")
      |> wait_for_live()
      |> pick_first_slot()
      |> submit_booking_form()
      |> assert_has("[data-testid='location-arranged-note']")
      |> mark_embedded()

    for width <- [640, 800, 1000], reduce: conn do
      acc ->
        acc
        |> resize_window(width, @height)
        |> assert_location_entry_unclipped("rhythm embedded confirmation width=#{width}px")
    end
  end

  defp create_user_with_arranged_location do
    user = create_onboarded_user()
    profile = Profiles.get_profile(user.id)
    insert(:calendar_integration, user_id: user.id, user: user)

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Embedded Confirmation Visit",
        duration_minutes: 30,
        is_active: true,
        locations: [in_person_location()]
      )

    {profile, Slugs.effective_slug(meeting_type)}
  end
end
