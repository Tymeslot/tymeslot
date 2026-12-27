defmodule Tymeslot.Bookings.GoogleUnlistedEventTest do
  @moduledoc """
  A booking whose Google event the host deleted while no sync token could report
  it: Google had expired the token, or there was none. The full listing that
  follows says nothing of what has gone, so the event it leaves out is asked for
  by its id, and the booking cancelled once Google says it is gone.

  Google is simulated over the HTTP client (`Tymeslot.Test.FakeGoogleCalendar`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Test.FakeGoogleCalendar
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.CheckGoogleBookingWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    google = FakeGoogleCalendar.start()
    {booking_calendar, other_calendar} = FakeGoogleCalendar.calendars()
    %{user: user} = create_always_bookable_profile()

    ctx = %{
      google: google,
      user: user,
      integration: FakeGoogleCalendar.integration(user),
      booking_calendar: booking_calendar,
      other_calendar: other_calendar
    }

    Map.put(ctx, :meeting, booking(ctx))
  end

  for token <- [:expired, :missing] do
    describe "an event deleted while the sync token was #{token}" do
      setup ctx do
        assert :ok = sync(ctx.integration)
        deleted = delete_unreported(ctx, ctx.meeting)
        assert :ok = lose_token(ctx, unquote(token))
        deleted
      end

      test "has its booking cancelled and the guest told once Google says it is gone", ctx do
        assert :ok = sync(ctx.integration)

        # That a listing leaves it out is no proof, and its row stays with it.
        assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
        assert cached?(ctx)

        assert :ok = check()

        assert %{status: :cancelled, calendar_sync_status: :externally_deleted} =
                 Repo.reload!(ctx.meeting)

        assert_enqueued(
          worker: EmailWorker,
          args: %{"action" => "send_cancellation_emails", "meeting_id" => ctx.meeting.id}
        )

        refute cached?(ctx)
      end

      test "keeps its booking when Google still has it by the time it is asked", ctx do
        assert :ok = sync(ctx.integration)
        FakeGoogleCalendar.restore(ctx.google, ctx.booking_calendar, ctx.event)

        assert :ok = check()
        assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
        refute_enqueued(worker: EmailWorker)
      end
    end
  end

  test "an event missing from a requested listing has its booking cancelled too", ctx do
    assert :ok = sync(ctx.integration)
    delete_unreported(ctx, ctx.meeting)

    assert :ok = sync(ctx.integration)
    refute_enqueued(worker: CheckGoogleBookingWorker)

    assert :ok = sync(ctx.integration, list_booking_calendar: true)
    assert :ok = check()
    assert Repo.reload!(ctx.meeting).status == :cancelled
  end

  test "an event moved to another calendar meanwhile keeps its booking, which follows it", ctx do
    FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
    FakeGoogleCalendar.forget_reported(ctx.google)
    FakeGoogleCalendar.expire_sync_token(ctx.google)

    assert :ok = sync(ctx.integration)
    assert :ok = check()

    meeting = Repo.reload!(ctx.meeting)
    assert {meeting.status, meeting.calendar_path} == {ctx.meeting.status, ctx.other_calendar}
    refute_enqueued(worker: EmailWorker)
  end

  # The search for it was refused, so its host was asked to decide.
  test "a booking its host was told of stands, whatever a later check finds", ctx do
    delete_unreported(ctx, ctx.meeting)
    FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 400)
    assert :ok = sync(ctx.integration, list_booking_calendar: true)
    assert :ok = check()
    assert CalendarEventMapping.missing_told?(Repo.reload!(ctx.meeting))

    FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)
    Repo.delete_all(where(Oban.Job, worker: ^inspect(CheckGoogleBookingWorker)))
    assert :ok = sync(ctx.integration, list_booking_calendar: true)
    assert :ok = check()

    assert Repo.reload!(ctx.meeting).status == ctx.meeting.status

    refute_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_cancellation_emails", "meeting_id" => ctx.meeting.id}
    )
  end

  # Google lists its dates, under ids of their own, and not the event booked.
  test "an event its host has made a series of keeps its booking", ctx do
    weekly = %{"recurrence" => ["RRULE:FREQ=WEEKLY;COUNT=3"]}
    id = ctx.meeting.provider_event_id
    FakeGoogleCalendar.change(ctx.google, ctx.booking_calendar, id, weekly)
    FakeGoogleCalendar.expire_sync_token(ctx.google)

    assert :ok = sync(ctx.integration)
    assert :ok = check()

    meeting = Repo.reload!(ctx.meeting)
    assert {meeting.status, meeting.provider_event_id} == {ctx.meeting.status, id}
    refute_enqueued(worker: EmailWorker)
  end

  test "an event the listing returns is not asked for", ctx do
    FakeGoogleCalendar.expire_sync_token(ctx.google)
    assert :ok = sync(ctx.integration)
    refute_enqueued(worker: CheckGoogleBookingWorker)
  end

  # It may have been deleted long ago, with host and guest agreed on it.
  test "an event nothing has ever seen is not asked for, until a listing has shown it", ctx do
    unseen = ctx.meeting |> Changeset.change(seen_calendar_event_id: nil) |> Repo.update!()
    event = delete_unreported(ctx, unseen).event
    FakeGoogleCalendar.expire_sync_token(ctx.google)
    assert :ok = sync(ctx.integration)
    refute_enqueued(worker: CheckGoogleBookingWorker)

    FakeGoogleCalendar.restore(ctx.google, ctx.booking_calendar, event)
    assert :ok = sync(ctx.integration, list_booking_calendar: true)
    delete_unreported(ctx, unseen)
    assert :ok = sync(ctx.integration, list_booking_calendar: true)
    assert :ok = check()
    assert Repo.reload!(unseen).status == :cancelled
  end

  test "an event beyond the listed window is not asked for", ctx do
    late = booking(ctx, 364 * 86_400 + 3600)
    delete_unreported(ctx, late)
    FakeGoogleCalendar.expire_sync_token(ctx.google)

    assert :ok = sync(ctx.integration)
    refute_enqueued(worker: CheckGoogleBookingWorker)
  end

  defp booking(ctx, start_offset \\ 86_400) do
    meeting =
      insert_meeting_for_user(ctx.user, %{
        calendar_integration_id: ctx.integration.id,
        calendar_path: ctx.booking_calendar,
        start_offset: start_offset
      })

    assert :ok =
             perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => "create"})

    Repo.reload!(meeting)
  end

  # Deleted by the host, with no delta left to say so.
  defp delete_unreported(ctx, meeting) do
    id = meeting.provider_event_id
    {_calendar, event} = ctx.google |> FakeGoogleCalendar.live_events() |> find_event(id)
    FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, id)
    FakeGoogleCalendar.forget_reported(ctx.google)
    %{event: event}
  end

  defp find_event(events, id),
    do: Enum.find(events, fn {_calendar, event} -> event["id"] == id end)

  defp lose_token(ctx, :expired), do: FakeGoogleCalendar.expire_sync_token(ctx.google)

  defp lose_token(ctx, :missing) do
    ctx.integration
    |> Repo.reload!()
    |> Changeset.change(google_sync_token: nil)
    |> Repo.update!()

    :ok
  end

  defp cached?(ctx) do
    match?(
      {:ok, _row},
      ProviderCalendarEventQueries.get_by_identifiers(ctx.integration.id, [
        ctx.meeting.provider_event_id
      ])
    )
  end

  defp sync(integration, opts \\ []) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    SyncCycle.run(loaded, opts)
  end

  defp check do
    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)
    perform_job(CheckGoogleBookingWorker, job.args)
  end
end
