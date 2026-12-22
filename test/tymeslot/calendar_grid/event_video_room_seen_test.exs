defmodule Tymeslot.CalendarGrid.EventVideoRoomSeenTest do
  @moduledoc """
  What the nightly scan records on a grid event's Talk room when it finds the
  event in the calendar cache. What it does once the event is missing is in
  `Tymeslot.CalendarGrid.EventVideoRoomPresenceTest`.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :video
  @moduletag :integration

  alias Tymeslot.CalendarGrid.EventVideoRoomQueries
  alias Tymeslot.Workers.ExpiredVideoRoomCleanupWorker

  # An iCalendar UID is the creating client's own, of any length.
  test "records an event whose iCalendar UID is longer than 255 characters as seen" do
    user = insert(:user)
    calendar = insert(:calendar_integration, user: user, provider: "google")
    start = DateTime.add(DateTime.utc_now(:second), 5, :day)
    ical_uid = String.duplicate("0", 300)

    {:ok, room} =
      EventVideoRoomQueries.insert(%{
        user_id: user.id,
        video_integration_id: insert(:talk_video_integration, user: user).id,
        provider: "nextcloud_talk",
        calendar_integration_id: calendar.id,
        event_uid: "grid-long-uid",
        provider_event_id: "googlehex-long-uid",
        provider_calendar_id: "primary",
        room_id: "room-long-uid",
        lobby_opens_at: start,
        ends_at: DateTime.add(start, 1800, :second)
      })

    insert(:provider_calendar_event,
      calendar_integration: calendar,
      provider: "google",
      provider_event_id: "googlehex-long-uid",
      uid: ical_uid
    )

    assert :ok = perform_job(ExpiredVideoRoomCleanupWorker, %{})

    assert %{event_ical_uid: ^ical_uid, event_seen_at: %DateTime{}} = Repo.reload!(room)
  end
end
