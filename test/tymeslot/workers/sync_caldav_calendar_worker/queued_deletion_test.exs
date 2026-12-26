defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.QueuedDeletionTest do
  @moduledoc """
  A host deletes a booking's calendar copy in the dashboard while the CalDAV
  server cannot be reached. The delete is queued, and the sync that carries it
  out cancels the booking and tells its guest.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.CalendarMock
  alias Tymeslot.Integrations.Calendar.CalDAV.QueueWiring
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.SessionMove
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @booking booking_uid()
  @unselected unselected()
  # A calendar the server has and the integration does not list.
  @made_since "/calendars/user/made-since/"

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    integration = integration(3)
    %{integration: integration, meeting: booking(integration, path1())}
  end

  test "the booking is cancelled once the server has deleted the event", ctx do
    delete_while_down(ctx)
    assert_kept(ctx.meeting, path1())

    serve_deletes(204)
    assert :ok = sync(ctx.integration)

    assert_received {:deleted, path}
    assert path == "#{path1()}#{@booking}.ics"
    assert_cancelled(ctx.meeting)
    refute @booking in cached_uids(ctx.integration)
  end

  test "it is cancelled when the event turns out to be gone already", ctx do
    delete_while_down(ctx)
    serve_deletes(404)

    assert :ok = sync(ctx.integration)

    assert_searched([path1(), path2(), @unselected])
    assert_cancelled(ctx.meeting)
    refute @booking in cached_uids(ctx.integration)
  end

  test "an event the host moved meanwhile is deleted where it is", ctx do
    delete_while_down(ctx)
    {href, _ical} = moved = moved_to(@unselected, ctx.meeting)
    old = "#{path1()}#{@booking}.ics"

    serve_deletes(&if(&1 == old, do: 404, else: 204), %{resources: %{@unselected => [moved]}})
    assert :ok = sync(ctx.integration)

    assert_received {:deleted, ^old}
    assert_received {:deleted, ^href}
    assert_cancelled(ctx.meeting)
  end

  test "one the host moved to a calendar of their own made since is deleted there", ctx do
    delete_while_down(ctx)
    {href, _ical} = moved = moved_to(@made_since, ctx.meeting)
    old = "#{path1()}#{@booking}.ics"

    serve_deletes(&if(&1 == old, do: 404, else: 204), with_made_since(moved))
    assert :ok = sync(ctx.integration)

    assert_received {:deleted, ^href}
    assert_cancelled(ctx.meeting)
  end

  test "it stands when the event is found only where it may be a colleague's copy", ctx do
    delete_while_down(ctx)
    {href, _ical} = moved = moved_to(@made_since, ctx.meeting)

    serve_deletes(
      404,
      Map.put(with_made_since(moved), :owners, %{@made_since => "/principals/grace/"})
    )

    sync(ctx.integration)

    refute_received {:deleted, ^href}
    assert_kept(ctx.meeting, path1())
  end

  test "it stands while the server cannot say whether the event is gone", ctx do
    delete_while_down(ctx)
    serve_deletes(404, %{failing: %{@unselected => 503}})

    sync(ctx.integration)

    assert_kept(ctx.meeting, path1())
    assert %{sync_state: "locally_deleted", sync_cancels_booking: true} = row(ctx.integration)
  end

  test "it stands while the server is still down", ctx do
    delete_while_down(ctx)
    serve_deletes(503)

    sync(ctx.integration)

    assert_kept(ctx.meeting, path1())
    assert row(ctx.integration).sync_state == "locally_deleted"
  end

  test "a delete Tymeslot queued itself, or one queued unmarked, cancels nothing", ctx do
    delete_while_down(ctx)
    assert :ok = QueueWiring.tag(ctx.meeting, :delete, %{})

    serve_deletes(204)
    assert :ok = sync(ctx.integration)

    assert_received {:deleted, _path}
    assert_kept(ctx.meeting, path1())
  end

  test "a change of the booking queued since replaces the delete", ctx do
    delete_while_down(ctx)
    assert :ok = QueueWiring.tag(ctx.meeting, :update, %{summary: "Moved"})
    assert %{sync_state: "locally_modified", sync_cancels_booking: false} = row(ctx.integration)
  end

  test "a booking moved since stands at its new time, its event to be written afresh", ctx do
    delete_while_down(ctx)
    moved = move(ctx.meeting)
    serve_deletes(204)

    assert :ok = sync(ctx.integration)

    # The old event goes; the update queued with the move writes the new one.
    assert_received {:deleted, _path}
    refute @booking in cached_uids(ctx.integration)
    assert_standing_at(moved)
  end

  test "a booking moved while the server deletes its event stands", ctx do
    delete_while_down(ctx)

    serve_deletes(fn _path ->
      send(self(), {:moved, move(ctx.meeting)})
      204
    end)

    assert :ok = sync(ctx.integration)

    assert_received {:moved, moved}
    assert_standing_at(moved)
  end

  test "a planned session moved since stands at its new time", ctx do
    session = ctx.meeting |> Changeset.change(planned: true) |> Repo.update!()
    delete_while_down(ctx)

    new_time = DateTime.add(session.start_time, 2, :day)
    assert {:ok, moved} = SessionMove.move(session, session.organizer_user_id, new_time, nil)
    serve_deletes(204)

    assert :ok = sync(ctx.integration)

    assert_received {:deleted, _path}
    assert_standing_at(moved)
  end

  test "a package date booked since the delete was queued is left alone", ctx do
    user = Repo.preload(ctx.integration, :user).user
    insert(:profile, user: user)

    type =
      insert(:meeting_type,
        user: user,
        max_participants: 1,
        fixed_dates: true,
        series_mode: :package
      )

    date =
      ctx.meeting
      |> Changeset.change(meeting_type_id: type.id, planned: true)
      |> Repo.update!()

    delete_while_down(ctx)
    insert(:participant, meeting: date)
    stored = {"#{path1()}#{@booking}.ics", ical_of(date)}
    serve_deletes(204, %{resources: %{path1() => [stored]}})

    assert :ok = sync(ctx.integration)

    refute_received {:deleted, _path}
    assert_kept(date, path1())
    assert %{sync_state: "locally_deleted", sync_attempts: 1} = row(ctx.integration)
  end

  defp delete_while_down(%{integration: integration, meeting: meeting}) do
    expect(CalendarMock, :delete_event, fn _uid, _context, _opts -> {:error, :network_error} end)

    assert {:error, %{retry: :queued}} =
             Changes.delete_event(meeting.organizer_user_id, row(integration))
  end

  defp move(meeting) do
    start_time = DateTime.add(meeting.start_time, 2, :day)

    new_times = %{
      start_time: start_time,
      end_time: DateTime.add(start_time, 1, :hour),
      duration_minutes: 60
    }

    assert {:ok, moved} = Reschedule.apply_new_time(meeting, new_times, nil, %{})
    moved
  end

  defp assert_standing_at(%{id: id, start_time: start_time}) do
    assert %{status: :confirmed, calendar_sync_status: nil, start_time: ^start_time} =
             Repo.get!(MeetingSchema, id)

    assert_enqueued(
      worker: CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => id}
    )

    refute_enqueued(worker: EmailWorker, args: %{"action" => "send_cancellation_emails"})
  end

  # Reports each DELETE to the test and answers it with `status`, or what
  # `status` says of its path; everything else as the account would.
  defp serve_deletes(status, overrides \\ %{}) do
    test = self()
    account = account(overrides)

    ReqTest.stub(:tymeslot_http, fn
      %{method: "DELETE"} = conn ->
        send(test, {:deleted, conn.request_path})
        answer = if is_function(status), do: status.(conn.request_path), else: status
        Conn.send_resp(conn, answer, "")

      conn ->
        CalDAVAccountStub.serve(conn, account)
    end)
  end

  defp with_made_since(resource) do
    %{
      calendars: [path1(), path2(), @unselected, @made_since],
      resources: %{@made_since => [resource]}
    }
  end

  defp row(integration) do
    {:ok, row} = ProviderCalendarEventQueries.get_by_uid(integration.id, @booking)
    row
  end
end
