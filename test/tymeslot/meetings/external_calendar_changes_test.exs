defmodule Tymeslot.Meetings.ExternalCalendarChangesTest do
  @moduledoc """
  An external deletion whose auto-cancel loses to a cancellation made
  through another path (the guest, the host, a second sync) while the
  deletion was being handled, and how often a host is told that an event is
  missing.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :meetings

  import Mox

  alias Ecto.Changeset
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.ExternalCalendarChanges
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingTransitionQueries
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  @armed_key :cancel_after_sync_status_update

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()

    TelemetryCapture.attach_handler(
      [[:tymeslot, :repo, :query]],
      &cancel_once_sync_status_is_recorded/3
    )

    user = insert(:user)
    integration = insert(:calendar_integration, user: user)

    meeting =
      insert(:meeting,
        organizer_user: user,
        calendar_integration_id: integration.id,
        provider_event_id: "provider-event-#{System.unique_integer([:positive])}"
      )

    %{meeting: meeting, integration: integration}
  end

  test "treats a cancellation that won the race as done, and keeps the deletion recorded",
       %{meeting: meeting} do
    Process.put(@armed_key, {:after_update, meeting.id})

    assert :ok = ExternalCalendarChanges.apply_change_to_meeting(meeting, :deleted)

    # The race was actually staged: the competing cancellation committed.
    refute Process.get(@armed_key)

    assert {:ok, reloaded} = MeetingQueries.get_meeting(meeting.id)
    assert reloaded.status == :cancelled
    assert reloaded.calendar_sync_status == :externally_deleted
    assert is_nil(reloaded.cancellation_reason)
  end

  # A sync reports a missing event on every run for as long as the booking
  # stands.
  describe "telling the host that an event is missing" do
    test "happens once, however often and long it is reported", %{meeting: meeting} do
      assert told_of_missing?(meeting)
      refute told_of_missing?(meeting)

      # Sent jobs are pruned while the booking still stands.
      Repo.delete_all(Oban.Job)
      refute told_of_missing?(meeting)
    end

    test "waits for a notice still to be sent, which tells of the booking as it then is", ctx do
      args = %{
        "action" => "send_external_booking_change",
        "meeting_id" => ctx.meeting.id,
        "discrepancy" => "deleted"
      }

      args |> EmailWorker.new(queue: :emails) |> Oban.insert!()

      assert :ok = ExternalCalendar.notify_event_missing(ctx.meeting)
      assert [%Oban.Job{args: ^args}] = all_enqueued(worker: EmailWorker)
    end

    test "happens again for a booking moved since", %{meeting: meeting} do
      assert told_of_missing?(meeting)

      meeting
      |> Changeset.change(
        start_time: DateTime.add(meeting.start_time, 1, :day),
        end_time: DateTime.add(meeting.end_time, 1, :day)
      )
      |> Repo.update!()

      assert told_of_missing?(meeting)
    end

    test "happens again once a sync has read the event from its calendar", ctx do
      meeting = ctx.meeting |> Changeset.change(calendar_path: "projects") |> Repo.update!()
      assert told_of_missing?(meeting)

      # A guest's copy of it.
      read(ctx.integration, meeting, "colleague")
      refute told_of_missing?(meeting)

      read(ctx.integration, meeting, "projects")
      assert told_of_missing?(meeting)
    end

    test "happens again once the event was written anew", %{meeting: meeting} do
      assert told_of_missing?(meeting)

      :ok =
        ExternalCalendar.record_event_standing(meeting.calendar_integration_id, [
          meeting.provider_event_id
        ])

      assert told_of_missing?(meeting)
    end

    test "is left for the next report when the notice cannot be queued", %{meeting: meeting} do
      JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :refused, fn ->
        assert {:error, :refused} = ExternalCalendar.notify_event_missing(meeting)
      end)

      assert Repo.reload!(meeting).missing_event_notice == nil
      refute_enqueued(worker: EmailWorker)
      assert told_of_missing?(meeting)
    end
  end

  # The notice counts as sent afterwards, and its job is kept as a finished one
  # is, so that a later notice is weighed against it.
  defp told_of_missing?(meeting) do
    assert :ok = ExternalCalendar.notify_event_missing(meeting)

    {count, _jobs} =
      Oban.Job
      |> where([job], job.state == "available")
      |> Repo.update_all(set: [state: "completed", completed_at: DateTime.utc_now()])

    count == 1
  end

  defp read(integration, meeting, calendar) do
    Sync.post_commit_reconciliation(integration, [
      %CalendarEvent{
        provider: :google,
        calendar_integration_id: integration.id,
        provider_event_id: meeting.provider_event_id,
        provider_calendar_id: calendar,
        uid: "read@example.com",
        all_day: false,
        start_at: meeting.start_time,
        end_at: meeting.end_time,
        synced_at: DateTime.utc_now()
      }
    ])
  end

  describe "telemetry" do
    setup do
      ref =
        TelemetryCapture.attach([
          [:tymeslot, :booking, :external_change],
          [:tymeslot, :booking, :cancelled]
        ])

      %{ref: ref}
    end

    test "a deleted event is counted once, with the cancellation it caused", %{
      meeting: meeting,
      ref: ref
    } do
      assert :ok = ExternalCalendarChanges.apply_change_to_meeting(meeting, :deleted)

      assert_received {[:tymeslot, :booking, :external_change], ^ref, %{count: 1}, metadata}
      assert metadata == %{kind: :externally_deleted}

      assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1}, metadata}
      assert metadata == %{by: :external_calendar}

      # The same deletion read again changes nothing and counts nothing.
      assert {:ok, reloaded} = MeetingQueries.get_meeting(meeting.id)
      assert :ok = ExternalCalendarChanges.apply_change_to_meeting(reloaded, :deleted)

      refute_received {[:tymeslot, :booking, :external_change], ^ref, _measurements, _metadata}
      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end

    test "a moved or edited event is counted once as modified, and cancels nothing", %{
      meeting: meeting,
      ref: ref
    } do
      assert :ok = ExternalCalendarChanges.apply_change_to_meeting(meeting, :modified)

      assert_received {[:tymeslot, :booking, :external_change], ^ref, %{count: 1}, metadata}
      assert metadata == %{kind: :externally_modified}
      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}

      assert {:ok, reloaded} = MeetingQueries.get_meeting(meeting.id)
      assert :ok = ExternalCalendarChanges.apply_change_to_meeting(reloaded, :modified)

      refute_received {[:tymeslot, :booking, :external_change], ^ref, _measurements, _metadata}
    end
  end

  # Runs in the calling process. Once the external deletion is recorded, the
  # auto-cancel re-reads the meeting and then writes; a concurrent
  # cancellation committing between that read and that write is the race.
  defp cancel_once_sync_status_is_recorded(_event, _measurements, metadata) do
    case {Process.get(@armed_key), metadata[:source], metadata[:query]} do
      {{:after_update, meeting_id}, "meetings", "UPDATE " <> _rest = query} ->
        if query =~ ~r/SET "calendar_sync_status"/,
          do: Process.put(@armed_key, {:after_read, meeting_id})

      {{:after_read, meeting_id}, "meetings", "SELECT " <> _rest} ->
        Process.delete(@armed_key)

        {:ok, _cancelled} =
          MeetingTransitionQueries.transition_to_cancelled(meeting_id,
            cancelled_at: DateTime.truncate(Clock.utc_now(), :second)
          )

      _other ->
        :ok
    end
  end
end
