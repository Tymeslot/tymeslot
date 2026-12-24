defmodule Tymeslot.Meetings.ExternalCalendarChangesIgnoredLogTest do
  @moduledoc """
  A change Tymeslot does not act on is found again by every sync for as long
  as the calendar keeps reporting it, so its line stays below info.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :meetings
  @moduletag sync: :logger

  alias Tymeslot.Meetings.ExternalCalendarChanges
  alias Tymeslot.Test.LogCapture

  test "a change to a meeting whose slot has elapsed is a debug line" do
    user = insert(:user)
    ended = DateTime.add(DateTime.utc_now(:second), -1, :day)

    %{id: id} =
      meeting =
      insert(:meeting,
        organizer_user: user,
        calendar_integration_id: insert(:calendar_integration, user: user).id,
        provider_event_id: "elapsed-event",
        start_time: DateTime.add(ended, -30, :minute),
        end_time: ended
      )

    LogCapture.attach(logger_level: :debug, scope: :test)

    assert :ok = ExternalCalendarChanges.apply_change_to_meeting(meeting, :deleted)

    assert %{level: :debug, meta: %{meeting_id: ^id, reason: reason}} =
             LogCapture.await_log("Ignoring external calendar signal")

    assert reason =~ "elapsed"
    assert Repo.reload!(meeting).calendar_sync_status == meeting.calendar_sync_status
  end
end
