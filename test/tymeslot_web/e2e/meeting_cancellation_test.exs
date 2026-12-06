defmodule TymeslotWeb.E2E.MeetingCancellationTest do
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Repo

  @moduletag :e2e
  @moduletag :meetings
  @moduletag sync: :browser

  test "guest cancels a meeting via the cancellation link", %{conn: conn} do
    user = create_onboarded_user()
    profile = Profiles.get_profile(user.id)

    meeting =
      insert(:meeting, %{
        organizer_user: user,
        organizer_user_id: user.id,
        status: :confirmed
      })

    conn =
      conn
      |> visit("/#{profile.username}/meeting/#{meeting.uid}/cancel")
      |> wait_for_live()
      |> assert_has("[data-testid='cancel-meeting']")
      |> click("[data-testid='cancel-meeting']")

    # Should show cancellation confirmed page
    assert_has(conn, "h1", text: "Meeting Cancelled")

    # The page follows the cancellation, so by now the row says so.
    assert %MeetingSchema{status: :cancelled, cancelled_at: %DateTime{}} =
             Repo.get!(MeetingSchema, meeting.id)
  end
end
