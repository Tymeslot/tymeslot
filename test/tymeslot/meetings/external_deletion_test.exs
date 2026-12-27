defmodule Tymeslot.Meetings.ExternalDeletionTest do
  @moduledoc """
  A booking whose calendar event the host deleted, when cancelling it fails or
  is cut short: it is cancelled later and its guest told, once, though the
  calendar never reports the deletion again.

  `:meck` stands in for the cancellation failing, or its process stopping, for
  which there is no other seam; it replaces the module for the whole VM, hence
  `async: false`.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :meetings
  @moduletag :integration
  @moduletag sync: :meck

  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueWiring
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.ExternalDeletion
  alias Tymeslot.Meetings.Workers.ExternalDeletionWorker
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker

  for {what, change} <- [
        "another time": [start_time: ~U[2030-06-05 11:00:00Z], end_time: ~U[2030-06-05 12:00:00Z]],
        "another event": [provider_event_id: "written-anew"]
      ] do
    test "a booking given #{what} since it was read is not cancelled for the old one's deletion" do
      integration = insert(:calendar_integration)

      read =
        insert(:meeting,
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id,
          provider_event_id: "deleted",
          status: :confirmed,
          start_time: ~U[2030-06-04 11:00:00Z],
          end_time: ~U[2030-06-04 12:00:00Z]
        )

      read |> Changeset.change(unquote(Macro.escape(change))) |> Repo.update!()

      assert :ok = ExternalCalendar.apply_external_calendar_change_to_meeting(read, :deleted)

      assert %{status: :confirmed, calendar_sync_status: nil} = Repo.reload!(read)
      assert all_enqueued() == []
    end
  end

  describe "a booking in a CalDAV calendar" do
    setup do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

      integration = integration(1)
      meeting = booking(integration, path1())
      serve(%{deltas: %{path1() => deleted()}})
      %{integration: integration, meeting: meeting}
    end

    test "is cancelled later when its cancellation fails, and the sync goes on", ctx do
      failing(fn _meeting -> {:error, :unavailable} end, fn ->
        sync_until_settled(ctx.integration)
      end)

      assert_standing(ctx.meeting)
      assert tokens(ctx.integration)[path1()] == "new"

      serve(%{})
      assert :ok = sync(ctx.integration)
      assert_standing(ctx.meeting)

      assert :ok = run_queued(ctx.meeting)
      assert_cancelled(ctx.meeting)
    end

    test "is cancelled later when the process stops before cancelling it", ctx do
      failing(fn _meeting -> exit(:stopped) end, fn ->
        assert {:snooze, wait} = sync(ctx.integration)
        later(wait)
        assert_raise Oban.CrashError, fn -> sync(ctx.integration) end
      end)

      assert_standing(ctx.meeting)
      assert :ok = run_queued(ctx.meeting)
      assert_cancelled(ctx.meeting)
    end

    # What the sync does between dropping the event from its cache, by which
    # alone it could find the booking again, and cancelling the booking.
    for step <- [accept_calendar_timing: 2, post_commit_reconciliation: 2] do
      @step step

      test "is cancelled later when the sync stops at #{elem(step, 0)}", ctx do
        stopping_at(@step, fn ->
          assert_raise Oban.CrashError, fn -> sync_until_settled(ctx.integration) end
        end)

        refute booking_uid() in cached_uids(ctx.integration)
        assert_standing(ctx.meeting)

        # The delta reports the deletion again, and the sync carries on.
        assert :ok = sync(ctx.integration)
        assert_standing(ctx.meeting)

        assert :ok = run_queued(ctx.meeting)
        assert_cancelled(ctx.meeting)
        assert [_told_once] = all_enqueued(worker: EmailWorker)
      end
    end

    test "is cancelled by the sync even when no later try can be queued", ctx do
      JobRefusal.refuse_inserts(JobRefusal.worker(ExternalDeletionWorker), :unavailable)
      sync_until_settled(ctx.integration)

      assert_cancelled(ctx.meeting)
      refute booking_uid() in cached_uids(ctx.integration)
    end

    test "is left alone when it was given a new time as the sync ran", ctx do
      start_time = DateTime.add(ctx.meeting.start_time, 2, :day)

      moving = fn _integration, _events ->
        ctx.meeting
        |> Repo.reload!()
        |> Changeset.change(
          start_time: start_time,
          end_time: DateTime.add(start_time, 1, :hour),
          calendar_sync_status: nil
        )
        |> Repo.update!()

        :ok
      end

      replacing(Sync, :post_commit_reconciliation, moving, fn ->
        assert {:snooze, wait} = sync(ctx.integration)
        later(wait)
        assert :ok = sync(ctx.integration)
      end)

      assert %{status: :confirmed, start_time: ^start_time} = Repo.reload!(ctx.meeting)
      refute_enqueued(worker: EmailWorker)
    end
  end

  describe "a booking whose event's delete was queued" do
    setup do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

      integration = integration(3)
      meeting = booking(integration, path1())
      assert :ok = QueueWiring.tag(meeting, :delete, %{cancels_booking: true})
      %{integration: integration, meeting: meeting}
    end

    test "is cancelled by the next sync when its deletion could not be recorded", ctx do
      serve_delete(204)

      replacing(ExternalDeletion, :record, fn _meeting -> raise "no connection" end, fn ->
        assert {:snooze, _wait} = sync(ctx.integration)
      end)

      assert_kept(ctx.meeting, path1())
      assert booking_uid() in cached_uids(ctx.integration)

      serve_delete(404)
      assert :ok = sync(ctx.integration)

      assert_cancelled(ctx.meeting)
      refute booking_uid() in cached_uids(ctx.integration)
    end

    test "is cancelled later when its cancellation is cut short", ctx do
      serve_delete(204)

      failing(fn _meeting -> exit(:stopped) end, fn ->
        assert_raise Oban.CrashError, fn -> sync(ctx.integration) end
      end)

      assert_standing(ctx.meeting)
      assert :ok = run_queued(ctx.meeting)
      assert_cancelled(ctx.meeting)
    end
  end

  describe "a booking known by its provider's id" do
    setup do
      integration = insert(:calendar_integration, provider: "google")
      start_time = DateTime.add(DateTime.utc_now(:second), 3, :day)

      meeting =
        insert(:meeting,
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id,
          provider_event_id: "booked",
          start_time: start_time,
          end_time: DateTime.add(start_time, 1, :hour)
        )

      %{integration: integration, meeting: meeting}
    end

    test "goes on being tried, and its guest is told once", ctx do
      cancellation_fails(ctx)
      assert_standing(ctx.meeting)

      failing(fn _meeting -> {:error, :unavailable} end, fn ->
        assert {:error, :unavailable} = run_queued(ctx.meeting)
      end)

      assert_standing(ctx.meeting)
      assert :ok = run_queued(ctx.meeting)
      assert :ok = run_queued(ctx.meeting)

      assert_cancelled(ctx.meeting)
      assert [_told_once] = all_enqueued(worker: EmailWorker)
    end

    test "is left alone once it was given a new time", ctx do
      cancellation_fails(ctx)

      start_time = DateTime.add(ctx.meeting.start_time, 2, :day)

      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(start_time: start_time, end_time: DateTime.add(start_time, 1, :hour))
      |> Repo.update!()

      assert :ok = run_queued(ctx.meeting)
      assert_standing(ctx.meeting)
    end

    test "is left alone when it ended before it could be cancelled", ctx do
      cancellation_fails(ctx)
      later(4 * 86_400)

      assert :ok = run_queued(ctx.meeting)
      assert_standing(ctx.meeting)
    end

    test "is left alone once the mark was withdrawn", ctx do
      cancellation_fails(ctx)

      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(calendar_sync_status: nil)
      |> Repo.update!()

      assert :ok = run_queued(ctx.meeting)
      assert %{status: :confirmed} = Repo.reload!(ctx.meeting)
      refute_enqueued(worker: EmailWorker)
    end

    test "marked as deleted long ago, with nothing queued, stays as it is", ctx do
      marked =
        ctx.meeting
        |> Changeset.change(calendar_sync_status: :externally_deleted)
        |> Repo.update!()

      assert :ok = report_deleted(ctx)
      assert_standing(marked)
      refute_enqueued(worker: ExternalDeletionWorker)
    end

    test "is cancelled later, its guest told, when the process stops as it is cancelled", ctx do
      cut_short(ctx)
      assert %{status: :confirmed} = Repo.reload!(ctx.meeting)

      assert :ok = run_queued(ctx.meeting)
      assert_cancelled(ctx.meeting)
      assert [_told_once] = all_enqueued(worker: EmailWorker)
    end

    test "still awaiting approval is withdrawn later when the process stops", ctx do
      hold(ctx.meeting)
      cut_short(ctx)
      assert %{status: :awaiting_approval} = Repo.reload!(ctx.meeting)

      assert :ok = run_queued(ctx.meeting)
      assert_cancelled(ctx.meeting)
      assert [_told_once] = all_enqueued(worker: EmailWorker)
    end

    for status <- [:confirmed, :awaiting_approval] do
      @status status

      test "#{status} is cancelled later when its guest could not be told", ctx do
        if @status == :awaiting_approval, do: hold(ctx.meeting)

        JobRefusal.with_refused_inserts(
          JobRefusal.action("send_cancellation_emails"),
          :unavailable,
          fn -> assert {:error, :unavailable} = report_deleted(ctx) end
        )

        assert %{status: @status} = Repo.reload!(ctx.meeting)

        assert :ok = run_queued(ctx.meeting)
        assert_cancelled(ctx.meeting)
        assert [_told_once] = all_enqueued(worker: EmailWorker)
      end
    end

    test "is cancelled at once even when no later try can be queued", ctx do
      JobRefusal.refuse_inserts(JobRefusal.worker(ExternalDeletionWorker), :unavailable)

      assert :ok = report_deleted(ctx)

      assert_cancelled(ctx.meeting)
      refute_enqueued(worker: ExternalDeletionWorker)
    end
  end

  describe "a session of a series awaiting approval" do
    setup do
      integration = insert(:calendar_integration, provider: "google")
      series = insert(:booking_series, organizer_user: integration.user, occurrences_count: 3)
      first_start = DateTime.add(DateTime.utc_now(:second), 7, :day)
      requested_at = DateTime.utc_now(:second)

      sessions =
        for {event, position} <- Enum.with_index(["booked", "second", "third"], 1) do
          start_time = DateTime.add(first_start, 7 * (position - 1), :day)

          insert(:meeting,
            series_id: series.id,
            series_position: position,
            organizer_user_id: integration.user_id,
            calendar_integration_id: integration.id,
            provider_event_id: event,
            start_time: start_time,
            end_time: DateTime.add(start_time, 1, :hour),
            status: :awaiting_approval,
            approval_requested_at: requested_at,
            approval_deadline_at: DateTime.add(requested_at, 1, :day)
          )
        end

      %{integration: integration, series: series, sessions: sessions, meeting: hd(sessions)}
    end

    test "is withdrawn with it later when the process stops", ctx do
      stop = fn _session -> exit(:stopped) end

      replacing(Approval, :clear_released_request, stop, fn ->
        assert catch_exit(report_deleted(ctx)) == :stopped
      end)

      assert Enum.all?(ctx.sessions, &(Repo.reload!(&1).status == :awaiting_approval))
      refute_enqueued(worker: EmailWorker)

      assert :ok = run_queued(ctx.meeting)
      assert_series_cancelled(ctx)
    end

    test "is withdrawn with it later when nobody could be told", ctx do
      JobRefusal.with_refused_inserts(
        JobRefusal.action("send_series_cancellation"),
        :unavailable,
        fn -> assert {:error, :unavailable} = report_deleted(ctx) end
      )

      assert Enum.all?(ctx.sessions, &(Repo.reload!(&1).status == :awaiting_approval))
      assert Repo.reload!(ctx.series).cancelled_at == nil
      refute_enqueued(worker: EmailWorker)

      assert :ok = run_queued(ctx.meeting)
      assert :ok = run_queued(ctx.meeting)
      assert_series_cancelled(ctx)
    end

    defp assert_series_cancelled(%{sessions: sessions, series: series}) do
      assert Enum.all?(sessions, &(Repo.reload!(&1).status == :cancelled))

      assert [%{args: %{"action" => "send_series_cancellation"} = args}] =
               all_enqueued(worker: EmailWorker)

      assert args["series_id"] == series.id
      assert args["cancelled_by"] == "organizer"
      assert Enum.sort(args["occurrence_ids"]) == sessions |> Enum.map(& &1.id) |> Enum.sort()
    end
  end

  # The account without the booking's event, answering its DELETE with `status`.
  defp serve_delete(status) do
    account = account(%{})

    ReqTest.stub(:tymeslot_http, fn
      %{method: "DELETE"} = conn -> Conn.send_resp(conn, status, "")
      conn -> CalDAVAccountStub.serve(conn, account)
    end)
  end

  defp report_deleted(%{integration: integration}),
    do: Sync.reconcile(integration.id, "booked", nil, :deleted)

  # The process stops while the cancellation queues what it owes.
  defp cut_short(ctx) do
    replacing(Events, :meeting_cancelled, fn _meeting, _opts -> exit(:stopped) end, fn ->
      assert catch_exit(report_deleted(ctx)) == :stopped
    end)
  end

  defp hold(meeting) do
    now = DateTime.utc_now(:second)

    meeting
    |> Changeset.change(
      status: :awaiting_approval,
      approval_requested_at: now,
      approval_deadline_at: DateTime.add(now, 1, :day)
    )
    |> Repo.update!()
  end

  defp cancellation_fails(ctx) do
    failing(fn _meeting -> {:error, :unavailable} end, fn ->
      assert {:error, :unavailable} = report_deleted(ctx)
    end)
  end

  defp failing(cancel, fun), do: replacing(Cancel, :execute_external, cancel, fun)

  # The first sync of a missing event stops at nothing: it only looks it up.
  defp stopping_at({function, 2}, fun) do
    stop = fn integration, events ->
      if booking_uid() in cached_uids(integration),
        do: :meck.passthrough([integration, events]),
        else: exit(:stopped)
    end

    replacing(Sync, function, stop, fun)
  end

  # `:no_link`, so that it outlives a sync that exits.
  defp replacing(module, function, replacement, fun) do
    :meck.new(module, [:passthrough, :no_link])
    :meck.expect(module, function, replacement)
    fun.()
  after
    :meck.unload(module)
  end

  # The job queued when the deletion was recorded.
  defp run_queued(meeting) do
    assert [%{args: %{"meeting_id" => meeting_id} = args}] =
             all_enqueued(worker: ExternalDeletionWorker)

    assert meeting_id == meeting.id
    perform_job(ExternalDeletionWorker, args)
  end

  defp assert_standing(meeting) do
    assert %{status: :confirmed, calendar_sync_status: :externally_deleted} =
             Repo.reload!(meeting)

    refute_enqueued(worker: EmailWorker)
  end
end
