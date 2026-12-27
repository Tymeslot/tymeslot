defmodule Tymeslot.Notifications.Email.CalendarSyncEmailsTest do
  @moduledoc """
  The host's notices about what their calendar did to a booking, raised by
  calendar sync code and sent from an email job, so that a failed send is
  retried rather than lost.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :emails
  @moduletag :integration

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.ExternalCalendarChanges
  alias Tymeslot.Workers.EmailWorker

  defmodule RaisingAdminAlerts do
    @moduledoc false
    @spec send_alert(term(), term()) :: no_return()
    def send_alert(_event, _payload), do: raise("admin alert failure")
  end

  setup :verify_on_exit!
  setup :capture_scoped_admin_alerts

  defp future_meeting(attrs \\ %{}) do
    start_time = DateTime.add(DateTime.utc_now(:second), 2, :day)

    insert(
      :meeting,
      Map.merge(
        %{
          status: :confirmed,
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute)
        },
        attrs
      )
    )
  end

  defp only_job(action) do
    assert [job] = all_enqueued(worker: EmailWorker, args: %{"action" => action})
    job
  end

  describe "a booking moved in the host's external calendar" do
    test "is scheduled, not sent, and the job tells the host" do
      meeting = future_meeting()
      test_pid = self()

      stub(EmailServiceMock, :send_external_booking_change, fn sent, email, discrepancy ->
        send(test_pid, {:notice, sent.id, email, discrepancy})
        {:ok, :sent}
      end)

      assert :ok = ExternalCalendarChanges.apply_change_to_meeting(meeting, :modified)
      refute_received {:notice, _id, _email, _discrepancy}

      job = only_job("send_external_booking_change")
      assert :ok = perform_job(EmailWorker, job.args)

      organizer_email = meeting.organizer_email
      meeting_id = meeting.id
      assert_received {:notice, ^meeting_id, ^organizer_email, :modified}
    end

    test "a failed send fails the job, so Oban retries it" do
      meeting = future_meeting()

      expect(EmailServiceMock, :send_external_booking_change, fn _meeting, _email, _discrepancy ->
        {:error, :smtp_down}
      end)

      assert :ok = ExternalCalendarChanges.apply_change_to_meeting(meeting, :modified)

      job = only_job("send_external_booking_change")
      assert {:error, _reason} = perform_job(EmailWorker, job.args)
    end
  end

  describe "a booking whose event is gone and could not be looked for" do
    setup do
      with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    end

    for {kind, capacity} <- [{"one-to-one", 1}, {"group", 5}] do
      test "the host of a #{kind} meeting is emailed that it still stands" do
        meeting = future_meeting(%{title: "Quarterly review", capacity: unquote(capacity)})

        assert :ok = ExternalCalendar.notify_event_missing(meeting)
        assert :ok = perform_job(EmailWorker, only_job("send_external_booking_change").args)

        assert_received {:email, email}
        assert [{_name, address}] = email.to
        assert address == meeting.organizer_email
        assert email.subject =~ "was deleted from your external calendar"

        for body <- [email.html_body, email.text_body] do
          assert body =~ "Quarterly review"
          assert body =~ "/dashboard/meetings"
        end

        assert email.html_body =~ "Tymeslot still has this booking on record"
        refute_received {:email, _to_anyone_else}
        assert Repo.reload!(meeting).status == :confirmed
      end
    end

    test "nobody is told of a meeting cancelled, over or awaiting a new time since" do
      past = DateTime.add(DateTime.utc_now(:second), -1, :hour)

      for changes <- [
            [status: :cancelled],
            [start_time: DateTime.add(past, -1, :hour), end_time: past],
            [reschedule_requested_at: past]
          ] do
        meeting = future_meeting()
        meeting |> Changeset.change(changes) |> Repo.update!()

        assert :ok = ExternalCalendar.notify_event_missing(meeting)
      end

      refute_enqueued(worker: EmailWorker)
    end
  end

  describe "a calendar event that cannot be written" do
    test "alerts the operator at once and tells the owner from a job" do
      meeting = future_meeting()
      test_pid = self()

      stub(EmailServiceMock, :send_calendar_sync_error, fn sent, reason ->
        send(test_pid, {:sync_error, sent.id, reason})
        {:ok, :sent}
      end)

      assert :ok = CalendarEventSync.notify_create_abandoned(meeting.id, :timeout)
      refute_received {:sync_error, _id, _reason}

      meeting_id = meeting.id
      assert_received {:send_alert, :calendar_sync_error, %{meeting_id: ^meeting_id}}

      job = only_job("send_calendar_sync_error")
      assert :ok = perform_job(EmailWorker, job.args)
      assert_received {:sync_error, ^meeting_id, ":timeout"}

      # The alert went out when the failure was known; the job does not repeat it.
      refute_received {:send_alert, :calendar_sync_error, _payload}
    end

    test "the owner is not asked to add the event of a booking that no longer needs one" do
      past = DateTime.add(DateTime.utc_now(:second), -1, :hour)

      for changes <- [
            [status: :cancelled, cancelled_at: past],
            [provider_event_id: "event-written-since"],
            [start_time: DateTime.add(past, -1, :hour), end_time: past]
          ] do
        meeting = future_meeting()
        assert :ok = CalendarEventSync.notify_create_abandoned(meeting.id, :timeout)

        assert [job] =
                 all_enqueued(
                   worker: EmailWorker,
                   args: %{"action" => "send_calendar_sync_error", "meeting_id" => meeting.id}
                 )

        meeting |> Changeset.change(changes) |> Repo.update!()

        # No stub: the email service refuses any call.
        assert {:discard, "The calendar no longer needs changing"} =
                 perform_job(EmailWorker, job.args)
      end
    end

    test "an operator alert that fails does not stop the owner being told" do
      meeting = future_meeting()
      with_scoped_config(:tymeslot, :admin_alerts_impl, RaisingAdminAlerts)

      capture_log(fn ->
        assert :ok = CalendarEventSync.notify_create_abandoned(meeting.id, :timeout)
      end)

      assert %{args: %{"meeting_id" => meeting_id}} = only_job("send_calendar_sync_error")
      assert meeting_id == meeting.id
    end

    test "a failed send fails the job, so Oban retries it" do
      meeting = future_meeting()

      expect(EmailServiceMock, :send_calendar_sync_error, fn _meeting, _reason ->
        {:error, :smtp_down}
      end)

      assert :ok = CalendarEventSync.notify_create_abandoned(meeting.id, :timeout)

      job = only_job("send_calendar_sync_error")
      assert {:error, _reason} = perform_job(EmailWorker, job.args)
    end
  end
end
