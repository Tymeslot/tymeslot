defmodule Tymeslot.Workers.CalendarEventWorker.OvertakenWriteTest do
  @moduledoc """
  A booking written again around a calendar outage: the first write waits, a
  later one lands. The first must not write the event again afterwards, over
  what its host has done to it since.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Ecto.Query
  import Mox

  import Tymeslot.WorkerTestHelpers,
    only: [
      booked_event: 2,
      persisted_job: 3,
      setup_calendar_scenario: 0,
      setup_calendar_scenario: 1
    ]

  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Meetings.ExternalCalendarChanges
  alias Tymeslot.Meetings.MeetingQueries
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

    assert_move_noticed(meeting)
  end

  # Asked for a minute ago, unlike an update as old: a later change is never
  # asked for as a create.
  test "is dropped when it is the booking's create", %{meeting: meeting} do
    waiting = waiting(meeting, "create", asked_minutes_ago: 1)
    expect(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> :ok end)

    assert %{success: 1} = run_update(meeting)
    refute Repo.reload(waiting)
    assert_move_noticed(meeting)
  end

  # Its own first run, yet the calendar has been out of reach since before the
  # host moved the event.
  test "keeps what the host did to the event while it waited", %{meeting: meeting} do
    waiting = waiting_update(meeting, asked_minutes_ago: 30)

    Repo.update_all(from(j in Oban.Job, where: j.id == ^waiting.id),
      set: [attempted_at: DateTime.utc_now()]
    )

    moved_to = DateTime.add(meeting.start_time, 5, :hour)

    expect(Tymeslot.CalendarMock, :fetch_event, fn _ref, read ->
      {:ok, [booked_event(read, start_at: moved_to, end_at: DateTime.add(moved_to, 1, :hour))]}
    end)

    expect(Tymeslot.CalendarMock, :update_event, fn _id, data, _ctx ->
      assert data.start_time == moved_to
      :ok
    end)

    assert %{success: 1} = run_update(meeting)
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

  describe "around the replacement of the booking's event" do
    setup do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario(provider: "outlook")
      {:ok, meeting} = MeetingQueries.update_meeting(meeting, %{provider_event_id: "first-event"})
      stub(Tymeslot.CalendarMock, :delete_event, fn "first-event", _ctx, _opts -> :ok end)

      %{integration: integration, meeting: meeting}
    end

    test "is dropped once the new event is written", %{integration: integration, meeting: meeting} do
      waiting = waiting_update(meeting, asked_minutes_ago: 30)

      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:ok, CreatedEvent.provider_minted("replacement-event")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _ctx ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      assert %{success: 1} = run_replacement(meeting)
      refute Repo.reload(waiting)
      assert_move_noticed(Repo.reload!(meeting))
    end

    # The new event was written by an earlier run, perhaps before the update
    # was asked for.
    test "is kept when only the old event was left to delete", %{meeting: meeting} do
      {:ok, _meeting} =
        MeetingQueries.update_meeting(meeting, %{provider_event_id: "replacement-event"})

      waiting = waiting_update(meeting, asked_minutes_ago: 30)

      assert %{success: 1} = run_replacement(meeting)
      assert Repo.reload(waiting)
    end
  end

  # Taking a Meet off a Google event writes the booking to it, unless the event
  # is gone: the waiting update is then what makes a new one.
  test "is kept when the event a Meet was to be taken off is gone" do
    %{meeting: meeting} = setup_calendar_scenario(provider: "google")
    {:ok, meeting} = MeetingQueries.update_meeting(meeting, %{provider_event_id: "first-event"})
    waiting = waiting_update(meeting, asked_minutes_ago: 30)
    expect(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> {:error, :not_found} end)

    assert %{success: 1} = run_replacement(meeting)
    assert Repo.reload(waiting)
  end

  defp assert_move_noticed(meeting) do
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

  defp run_replacement(meeting) do
    {:ok, _job} = CalendarEventScheduler.schedule_calendar_replacement(meeting.id, "first-event")
    Oban.drain_queue(queue: :calendar_events)
  end

  defp run_update(meeting) do
    {:ok, :scheduled} = CalendarJobs.schedule_job(meeting, "update")
    Oban.drain_queue(queue: :calendar_events)
  end

  defp waiting_update(meeting, opts), do: waiting(meeting, "update", opts)

  defp waiting(meeting, action, asked_minutes_ago: minutes) do
    CalendarEventWorker
    |> persisted_job(%{"action" => action, "meeting_id" => meeting.id}, schedule_in: 3_600)
    |> asked(minutes)
  end

  defp asked(job, minutes_ago) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)]
    )

    job
  end
end
