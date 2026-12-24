defmodule Tymeslot.Migrations.KeepUnsentCalendarCreatesAsCreatesTest do
  @moduledoc """
  Drives `20261223192609_keep_unsent_calendar_creates_as_creates`: which
  queued calendar changes it marks as creates, and that it leaves every other
  row alone.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :migrations
  @moduletag :calendar
  @moduletag sync: :migrations

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_223_192_609

  setup do
    now = DateTime.utc_now(:microsecond)

    %{
      unsent: [
        calendar_integration: insert(:calendar_integration, provider: "caldav"),
        provider: "caldav",
        created_by_tymeslot: true,
        sync_state: "locally_modified",
        start_at: DateTime.add(now, 1, :day),
        end_at: DateTime.add(now, 2, :day)
      ],
      now: now
    }
  end

  defp queued(unsent, changes),
    do: insert(:provider_calendar_event, Keyword.merge(unsent, changes))

  defp state(row), do: Repo.reload!(row).sync_state

  test "an event that never reached the server is queued as a create", %{unsent: unsent} do
    timed = queued(unsent, sync_attempts: 10, sync_last_error: "Not found")

    all_day =
      queued(unsent,
        all_day: true,
        start_at: nil,
        end_at: nil,
        start_date: Date.add(Date.utc_today(), 1),
        end_date: Date.add(Date.utc_today(), 2)
      )

    MigrationRunner.replay!(@version)

    assert %{sync_state: "locally_created", sync_attempts: 10} = Repo.reload!(timed)
    assert state(all_day) == "locally_created"
  end

  test "an event the server has held stays an update", %{unsent: unsent} do
    rows =
      for held <- [
            [provider_event_id: "/cal/a.ics"],
            [etag: "\"v1\""],
            [raw_ical: "BEGIN:VCALENDAR"],
            [created_by_tymeslot: false]
          ],
          do: queued(unsent, held)

    MigrationRunner.replay!(@version)

    assert Enum.map(rows, &state/1) == List.duplicate("locally_modified", 4)
  end

  test "an event that has ended or belongs to a booking is left alone", %{
    unsent: unsent,
    now: now
  } do
    ended =
      queued(unsent, start_at: DateTime.add(now, -2, :day), end_at: DateTime.add(now, -1, :day))

    booked = queued(unsent, uid: "booked@tymeslot.com")
    insert(:meeting, calendar_uid: "booked@tymeslot.com")

    MigrationRunner.replay!(@version)

    assert state(ended) == "locally_modified"
    assert state(booked) == "locally_modified"
  end

  test "rows with nothing to send, or a delete, keep their state", %{unsent: unsent} do
    synced = queued(unsent, sync_state: "synced")
    deleted = queued(unsent, sync_state: "locally_deleted")

    MigrationRunner.replay!(@version)

    assert state(synced) == "synced"
    assert state(deleted) == "locally_deleted"
  end
end
