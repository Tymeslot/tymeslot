defmodule Tymeslot.Workers.CalendarEventWorker.OvertakenUpdateTest do
  @moduledoc """
  A booking changed twice around a calendar outage: the first update waits, the
  second one lands. The first must not write the event again later, over what
  its host has done to it since.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Ecto.Query
  import Mox
  import Tymeslot.WorkerTestHelpers, only: [persisted_job: 3, setup_calendar_scenario: 0]

  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Meetings.ExternalCalendarChanges
  alias Tymeslot.Workers.CalendarEventWorker

  setup :verify_on_exit!

  setup do
    %{meeting: meeting} = setup_calendar_scenario()
    %{meeting: meeting}
  end

  test "is dropped, and a move the host makes afterwards is noticed", %{meeting: meeting} do
    waiting = waiting_update(meeting, asked_minutes_ago: 30)
    expect(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> :ok end)

    assert %{success: 1} = run_update(meeting)
    refute Repo.reload(waiting)

    assert :ok =
             ExternalCalendarChanges.apply_change(
               meeting.calendar_integration_id,
               meeting.provider_event_id,
               meeting.calendar_uid,
               :modified,
               snapshot_at: DateTime.utc_now()
             )

    assert Repo.reload!(meeting).calendar_sync_status == :externally_modified
  end

  # An update asked for after the running one read the booking is taken in by
  # this one, so it still has something to write.
  test "is kept while it may stand for a later change", %{meeting: meeting} do
    waiting = waiting_update(meeting, asked_minutes_ago: 6)
    expect(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> :ok end)

    {:ok, :scheduled} = CalendarJobs.schedule_job(meeting, "update")
    asked(waiting, 4)

    assert %{success: 1} = Oban.drain_queue(queue: :calendar_events)
    assert Repo.reload(waiting)
  end

  test "is kept when the later update fails too", %{meeting: meeting} do
    waiting = waiting_update(meeting, asked_minutes_ago: 30)

    expect(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx ->
      {:error, :server_error}
    end)

    assert %{success: 0} = run_update(meeting)
    assert Repo.reload(waiting)
  end

  test "is another booking's own", %{meeting: meeting} do
    %{meeting: other} = setup_calendar_scenario()
    waiting = waiting_update(other, asked_minutes_ago: 30)
    expect(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> :ok end)

    assert %{success: 1} = run_update(meeting)
    assert Repo.reload(waiting)
  end

  defp run_update(meeting) do
    {:ok, :scheduled} = CalendarJobs.schedule_job(meeting, "update")
    Oban.drain_queue(queue: :calendar_events)
  end

  defp waiting_update(meeting, asked_minutes_ago: minutes) do
    CalendarEventWorker
    |> persisted_job(%{"action" => "update", "meeting_id" => meeting.id}, schedule_in: 3_600)
    |> asked(minutes)
  end

  defp asked(job, minutes_ago) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)]
    )

    job
  end
end
