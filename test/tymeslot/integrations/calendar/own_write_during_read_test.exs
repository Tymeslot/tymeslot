defmodule Tymeslot.Integrations.Calendar.OwnWriteDuringReadTest do
  @moduledoc """
  A booker reschedules while the host's calendar is being read, and the
  calendar job that moves the event finishes before the read does. The read
  holds the old time, which is Tymeslot's own change unseen and no move of the
  host's: they are not told of one.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Oban.Job
  alias Req.Test, as: ReqTest
  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  describe "a CalDAV calendar" do
    setup do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
      :ok
    end

    test "read in full does not report the booker's reschedule as the host's" do
      integration = integration(3)
      meeting = booking(integration, path1())

      serve_while(%{resources: %{path1() => [at_the_old_time(meeting)]}}, fn ->
        finish_calendar_job(meeting)
      end)

      assert :ok = sync(integration)
      refute_host_told(meeting)
    end

    test "read as a delta does not report the booker's reschedule as the host's" do
      integration = integration(1)
      meeting = booking(integration, path1())

      serve_while(%{deltas: %{path1() => %{changed: [at_the_old_time(meeting)]}}}, fn ->
        finish_calendar_job(meeting)
      end)

      assert :ok = sync(integration)
      refute_host_told(meeting)
    end

    test "searched for a missing event does not report the booker's reschedule either" do
      integration = integration(3)
      meeting = booking(integration, path1())
      {_href, old} = at_the_old_time(meeting)
      account = account(%{resources: %{unselected() => [{"#{unselected()}moved.ics", old}]}})

      ReqTest.stub(:tymeslot_http, fn conn ->
        if conn.method == "REPORT" and conn.request_path == unselected(),
          do: finish_calendar_job(meeting)

        CalDAVAccountStub.serve(conn, account)
      end)

      assert :ok = sync(integration)
      assert_kept(meeting, unselected())
    end

    test "still reports a move the host made after Tymeslot's last write" do
      integration = integration(3)
      meeting = booking(integration, path1())
      finish_calendar_job(meeting)
      serve(%{resources: %{path1() => [at_the_old_time(meeting)]}})

      assert :ok = sync(integration)
      assert_host_told(meeting)
    end
  end

  describe "a Google calendar" do
    setup do
      booking_calendar = %{"id" => "primary", "selected" => true, "name" => "Primary"}
      other = %{"id" => "other", "selected" => true, "name" => "Other"}

      inserted =
        insert(:calendar_integration,
          provider: "google",
          google_sync_token: "valid-token",
          default_booking_calendar_id: "primary",
          calendar_list: [booking_calendar, other]
        )

      {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
      start_time = DateTime.add(DateTime.utc_now(:second), 30, :day)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          organizer_user_id: integration.user_id,
          provider_event_id: "evt-1",
          status: :confirmed,
          start_time: start_time,
          end_time: DateTime.add(start_time, 1, :hour)
        )

      %{integration: integration, meeting: meeting}
    end

    test "read as a delta does not report the booker's reschedule as the host's", ctx do
      google(fn ->
        finish_calendar_job(ctx.meeting)
        [google_event(ctx.meeting)]
      end)

      assert :ok = SyncCycle.run(ctx.integration)
      refute_host_told(ctx.meeting)
    end

    test "listed in full does not report the booker's reschedule as the host's", ctx do
      google(fn -> [] end, fn ->
        finish_calendar_job(ctx.meeting)
        [google_event(ctx.meeting)]
      end)

      assert :ok = SyncCycle.run(ctx.integration)
      refute_host_told(ctx.meeting)
    end

    test "still reports a move the host made after Tymeslot's last write", ctx do
      finish_calendar_job(ctx.meeting)
      google(fn -> [google_event(ctx.meeting)] end)

      assert :ok = SyncCycle.run(ctx.integration)
      assert_host_told(ctx.meeting)
    end
  end

  # The delta of the booking calendar, and the listing of the other one.
  defp google(delta, listing \\ fn -> [] end) do
    expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:ok, %{events: delta.(), next_sync_token: "next-token"}}
    end)

    stub(GoogleCalendarAPIMock, :list_events, fn _integration, calendar_id, _from, _to ->
      {:ok, if(calendar_id == "other", do: listing.(), else: [])}
    end)
  end

  defp google_event(meeting) do
    start_at = old_time(meeting)

    %{
      "id" => "evt-1",
      "iCalUID" => "evt-1@google.com",
      "status" => "confirmed",
      "start" => %{"dateTime" => DateTime.to_iso8601(start_at)},
      "end" => %{"dateTime" => start_at |> DateTime.add(1, :hour) |> DateTime.to_iso8601()}
    }
  end

  defp old_time(meeting), do: DateTime.add(meeting.start_time, -3, :hour)

  defp at_the_old_time(meeting),
    do: {"#{path1()}#{booking_uid()}.ics", ical_at(booking_uid(), old_time(meeting))}

  # Answers the sync from the account, `during` running once the first
  # calendar has been asked and before it has answered.
  defp serve_while(overrides, during) do
    account = account(overrides)

    ReqTest.stub(:tymeslot_http, fn conn ->
      if conn.method == "REPORT" and conn.request_path == path1(), do: during.()
      CalDAVAccountStub.serve(conn, account)
    end)
  end

  defp finish_calendar_job(meeting) do
    {:ok, _scheduled} = CalendarJobs.schedule_job(meeting, "update")

    Repo.update_all(
      from(j in Job, where: j.queue == "calendar_events"),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )
  end

  defp refute_host_told(meeting) do
    assert %{status: :confirmed, calendar_sync_status: nil} = Repo.reload!(meeting)
    refute_enqueued(worker: EmailWorker)
  end

  defp assert_host_told(meeting) do
    assert %{status: :confirmed, calendar_sync_status: :externally_modified} =
             Repo.reload!(meeting)

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_external_booking_change", "meeting_id" => meeting.id}
    )
  end
end
