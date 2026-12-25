defmodule Tymeslot.Migrations.MarkEventsDeletedForNewTimesTest do
  @moduledoc """
  `20261225033901_mark_events_deleted_for_new_times` marks the event of a
  meeting whose host has asked for a new time as deleted by Tymeslot, and
  leaves every other meeting's event to be looked for.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :meetings
  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.MeetingTestHelpers

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_225_033_901

  test "marks the event of a meeting awaiting a new time, by the id it goes by" do
    %{user: user} = create_user_with_profile()
    integration = insert(:calendar_integration, user: user)
    now = DateTime.utc_now(:second)

    attrs = %{calendar_integration_id: integration.id, reschedule_requested_at: now}
    minted = insert_meeting_for_user(user, Map.put(attrs, :provider_event_id, "AAMk-event"))
    by_uid = insert_meeting_for_user(user, attrs)
    standing = insert_meeting_for_user(user, %{attrs | reschedule_requested_at: nil})

    marked =
      insert_meeting_for_user(
        user,
        Map.merge(attrs, %{provider_event_id: "newer", deleted_calendar_event_id: "older"})
      )

    MigrationRunner.rerun!(@version)

    assert Repo.reload!(minted).deleted_calendar_event_id == "AAMk-event"
    assert Repo.reload!(by_uid).deleted_calendar_event_id == by_uid.calendar_uid
    assert Repo.reload!(standing).deleted_calendar_event_id == nil
    assert Repo.reload!(marked).deleted_calendar_event_id == "older"
  end
end
