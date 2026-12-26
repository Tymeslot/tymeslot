defmodule Tymeslot.Bookings.GoogleMovedEventTest do
  @moduledoc """
  A booking whose Google event the host has moved to another of their
  calendars. The booking stands, its guest is told nothing, and what changes
  about it later reaches the event where it is now.

  Google is simulated over the HTTP client (`Tymeslot.Test.FakeGoogleCalendar`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Ecto.Query, only: [where: 2]
  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.RescheduleRequest
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Repo
  alias Tymeslot.Test.FakeGoogleCalendar
  alias Tymeslot.Test.JobRefusal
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

    integration = FakeGoogleCalendar.integration(user)

    meeting =
      insert_meeting_for_user(user, %{
        calendar_integration_id: integration.id,
        calendar_path: booking_calendar
      })

    assert :ok = run(meeting, "create")

    %{
      google: google,
      integration: integration,
      meeting: Repo.reload!(meeting),
      booking_calendar: booking_calendar,
      other_calendar: other_calendar
    }
  end

  describe "a sync that finds the event gone from the booking calendar" do
    test "keeps the booking and follows the event, which later changes reach", ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)

      assert :ok = sync(ctx.integration)

      meeting = Repo.reload!(ctx.meeting)
      assert meeting.status == ctx.meeting.status
      assert meeting.calendar_path == ctx.other_calendar
      assert meeting.provider_event_id == ctx.meeting.provider_event_id
      refute_enqueued(worker: EmailWorker)

      reschedule(meeting)
      assert :ok = run(meeting, "update")
      assert [{calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar
      assert starts_at(event) == Repo.reload!(meeting).start_time

      # The cancellation is read again, as after a sync cut short.
      assert :ok = sync(ctx.integration)
      assert Repo.reload!(meeting).status == ctx.meeting.status

      meeting |> Repo.reload!() |> Changeset.change(status: :cancelled) |> Repo.update!()
      assert :ok = run(meeting, "delete")
      assert FakeGoogleCalendar.live_events(ctx.google) == []
    end

    test "takes the new end of an event made longer as it was moved", ctx do
      id = ctx.meeting.provider_event_id
      FakeGoogleCalendar.move(ctx.google, id)
      new_end = DateTime.add(ctx.meeting.end_time, 900, :second)

      FakeGoogleCalendar.change(ctx.google, ctx.other_calendar, id, %{
        "end" => %{"dateTime" => DateTime.to_iso8601(new_end)}
      })

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).end_time == new_end
    end

    test "takes no time the guest gave the booking during the search for the host's", ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)

      FakeGoogleCalendar.after_lookup(ctx.google, ctx.other_calendar, fn ->
        reschedule_in_calendar(ctx.meeting)
      end)

      assert :ok = sync(ctx.integration)

      assert Repo.reload!(ctx.meeting).calendar_path == ctx.other_calendar
      refute_enqueued(worker: EmailWorker)
    end

    test "cancels the booking when no calendar has the event", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "cancels the booking when only a guest's copy of the event is left", ctx do
      [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      shared = FakeGoogleCalendar.share_calendar(ctx.google)
      FakeGoogleCalendar.put_copy(ctx.google, shared, event)
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, event["id"])

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    test "keeps the booking, and looks for its event again, when a calendar gives no answer",
         ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      assert :ok = sync(ctx.integration)
      assert {:snooze, _seconds} = check()
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
      assert Repo.reload!(ctx.meeting).calendar_path == ctx.booking_calendar

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      assert :ok = check()
      assert Repo.reload!(ctx.meeting).calendar_path == ctx.other_calendar
      refute_enqueued(worker: EmailWorker)
    end

    test "cancels the booking later when the event was deleted and a calendar gave no answer",
         ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      assert :ok = sync(ctx.integration)
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      assert :ok = check()
      assert Repo.reload!(ctx.meeting).status == :cancelled
    end

    for asked_by <- [:sync, :check] do
      test "keeps a booking its guest moves while the #{asked_by} looks for its deleted event",
           ctx do
        FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)

        look =
          case unquote(asked_by) do
            :sync -> fn -> sync(ctx.integration) end
            :check -> check_queued_by_sync(ctx)
          end

        FakeGoogleCalendar.after_lookup(ctx.google, ctx.other_calendar, fn ->
          reschedule(ctx.meeting)
        end)

        assert :ok = look.()

        moved = Repo.reload!(ctx.meeting)
        assert moved.start_time == DateTime.add(ctx.meeting.start_time, 3600, :second)
        assert moved.status == ctx.meeting.status
        assert moved.calendar_sync_status == nil
        refute_enqueued(worker: EmailWorker)

        # The reschedule's own job, still to run, writes the event anew.
        assert :ok = run(moved, "update")
        assert [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
        assert starts_at(event) == moved.start_time
      end
    end

    # The host's new event must block its time whatever becomes of the booking.
    test "takes in the account's other changes while a calendar gives no answer", ctx do
      [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      new = Map.merge(event, %{"id" => "dentist", "iCalUID" => "dentist@google.com"})
      FakeGoogleCalendar.put_copy(ctx.google, ctx.booking_calendar, new)
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, event["id"])
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      assert :ok = sync(ctx.integration)

      assert {:ok, _row} =
               ProviderCalendarEventQueries.get_by_uid(ctx.integration.id, "dentist@google.com")

      assert reload(ctx.integration).google_sync_token == "next-token"
    end

    test "keeps the booking and asks its host to look when no answer comes for three days",
         ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
      assert :ok = sync(ctx.integration)

      assert {:snooze, _seconds} = check(inserted_at: hours_ago(71))
      refute_enqueued(worker: EmailWorker)

      assert :ok = check(inserted_at: hours_ago(72))
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status

      assert_enqueued(
        worker: EmailWorker,
        args: %{"meeting_id" => ctx.meeting.id, "discrepancy" => "deleted"}
      )
    end

    test "leaves alone a booking that has another event by the time it is looked for", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
      assert :ok = sync(ctx.integration)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      ctx.meeting |> Changeset.change(provider_event_id: "rewritten") |> Repo.update!()

      assert :ok = check()
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
    end

    test "reads the cancellation again when the check could not be queued", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      JobRefusal.with_refused_inserts(
        JobRefusal.worker(CheckGoogleBookingWorker),
        :refused,
        fn -> assert {:error, _reason} = sync(ctx.integration) end
      )

      assert reload(ctx.integration).google_sync_token == "valid-token"
    end

    test "looks again when the host's notice cannot be queued, and tells them once", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 403)

      JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :refused, fn ->
        assert :ok = sync(ctx.integration)
        assert {:snooze, _seconds} = check()
      end)

      assert Repo.reload!(ctx.meeting).missing_event_notice == nil
      refute_enqueued(worker: EmailWorker, args: %{"action" => "send_external_booking_change"})

      assert :ok = check()

      assert [_notice] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{"action" => "send_external_booking_change"}
               )

      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
    end

    test "keeps the booking and asks its host to look when a calendar refuses to say", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 403)

      assert :ok = sync(ctx.integration)
      assert reload(ctx.integration).google_sync_token == "next-token"
      assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
      assert_enqueued(worker: EmailWorker)
    end
  end

  for whereabouts <- ["followed its event", "was made"] do
    describe "a booking that #{whereabouts} into a calendar no sync reads" do
      setup ctx do
        if unquote(whereabouts) == "was made" do
          start = DateTime.add(ctx.meeting.start_time, 1, :day)

          meeting =
            insert(:meeting,
              organizer_user_id: ctx.integration.user_id,
              calendar_integration_id: ctx.integration.id,
              calendar_path: ctx.other_calendar,
              start_time: start,
              end_time: DateTime.add(start, 30, :minute)
            )

          assert :ok = run(meeting, "create")
          %{meeting: Repo.reload!(meeting)}
        else
          FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
          assert :ok = sync(ctx.integration)
          FakeGoogleCalendar.forget_reported(ctx.google)
          %{meeting: Repo.reload!(ctx.meeting)}
        end
      end

      test "is cancelled once its event is deleted", ctx do
        assert ctx.meeting.calendar_path == ctx.other_calendar
        FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)

        assert :ok = sync(ctx.integration)
        # Not before it has been looked for once more.
        assert Repo.reload!(ctx.meeting).status == ctx.meeting.status

        assert :ok = check()
        assert Repo.reload!(ctx.meeting).status == :cancelled
      end

      test "stands, and nobody is told, while its event does", ctx do
        assert :ok = sync(ctx.integration)

        assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
        refute_enqueued(worker: CheckGoogleBookingWorker)
        refute_enqueued(worker: EmailWorker)
      end

      test "takes the new end of its event", ctx do
        new_end = DateTime.add(ctx.meeting.end_time, 900, :second)

        FakeGoogleCalendar.change(
          ctx.google,
          ctx.other_calendar,
          ctx.meeting.provider_event_id,
          %{"end" => %{"dateTime" => DateTime.to_iso8601(new_end)}}
        )

        assert :ok = sync(ctx.integration)
        assert Repo.reload!(ctx.meeting).end_time == new_end
      end

      test "stands while Google does not answer for its event", ctx do
        FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)

        for status <- [503, 403] do
          FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, status)
          assert :ok = sync(ctx.integration)
        end

        refute_enqueued(worker: CheckGoogleBookingWorker)
        assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
      end

      test "is not taken for moved by its host when its guest moves it meanwhile", ctx do
        FakeGoogleCalendar.after_lookup(ctx.google, ctx.other_calendar, fn ->
          reschedule_in_calendar(ctx.meeting)
        end)

        assert :ok = sync(ctx.integration)

        assert Repo.reload!(ctx.meeting).start_time != ctx.meeting.start_time
        assert Repo.reload!(ctx.meeting).calendar_sync_status == nil
        refute_enqueued(worker: EmailWorker)
      end

      # The colleague's calendar then answers as if it had no event.
      test "stands, and its host is told once, when the account loses the calendar", ctx do
        FakeGoogleCalendar.lose_calendar(ctx.google, ctx.other_calendar)

        for _run <- 1..2 do
          assert :ok = sync(ctx.integration)
          if all_enqueued(worker: CheckGoogleBookingWorker) != [], do: assert(:ok = check())
        end

        assert Repo.reload!(ctx.meeting).status == ctx.meeting.status
        assert [%{args: %{"discrepancy" => "deleted"}}] = all_enqueued(worker: EmailWorker)
      end
    end
  end

  test "asks for no more than twenty events of bookings in other calendars in one sync", ctx do
    for days <- 1..25 do
      start = DateTime.add(ctx.meeting.start_time, days, :day)

      insert(:meeting,
        organizer_user_id: ctx.integration.user_id,
        calendar_integration_id: ctx.integration.id,
        calendar_path: ctx.other_calendar,
        provider_event_id: "booking-#{days}",
        start_time: start,
        end_time: DateTime.add(start, 30, :minute)
      )
    end

    assert :ok = sync(ctx.integration)
    assert length(lookups(ctx.google, ctx.other_calendar)) == 20
  end

  # Every sync finds the event missing for as long as the booking stands.
  test "looks for a missing event once an hour at most", ctx do
    ctx.meeting |> Changeset.change(calendar_path: ctx.other_calendar) |> Repo.update!()
    assert :ok = sync(ctx.integration)
    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)

    job
    |> Changeset.change(state: "completed", completed_at: DateTime.utc_now())
    |> Repo.update!()

    assert :ok = sync(ctx.integration)
    refute_enqueued(worker: CheckGoogleBookingWorker)

    job |> Changeset.change(completed_at: hours_ago(2)) |> Repo.update!()
    assert :ok = sync(ctx.integration)
    assert_enqueued(worker: CheckGoogleBookingWorker)
  end

  test "looks for it once a day at most once its host has been told", ctx do
    FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
    FakeGoogleCalendar.forget_reported(ctx.google)
    ctx.meeting |> Changeset.change(calendar_path: ctx.other_calendar) |> Repo.update!()
    [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
    FakeGoogleCalendar.lose_calendar(ctx.google, ctx.other_calendar)

    assert :ok = sync(ctx.integration)
    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)
    assert :ok = perform_job(CheckGoogleBookingWorker, job.args)
    assert CalendarEventMapping.missing_told?(Repo.reload!(ctx.meeting))

    job |> Changeset.change(state: "completed", completed_at: hours_ago(23)) |> Repo.update!()
    assert :ok = sync(ctx.integration)
    refute_enqueued(worker: CheckGoogleBookingWorker)

    job |> Changeset.change(completed_at: hours_ago(25)) |> Repo.update!()
    assert :ok = sync(ctx.integration)
    assert_enqueued(worker: CheckGoogleBookingWorker)

    # An event that is back is noticed by the next sync, without a check.
    FakeGoogleCalendar.restore(ctx.google, ctx.other_calendar, event)
    assert :ok = sync(ctx.integration)
    assert Repo.reload!(ctx.meeting).missing_event_notice == nil
  end

  # One that Google does not answer is asked again for three days.
  test "adds no second look to one that has been waiting for hours", ctx do
    ctx.meeting |> Changeset.change(calendar_path: ctx.other_calendar) |> Repo.update!()
    assert :ok = sync(ctx.integration)
    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)

    for state <- ["scheduled", "executing"] do
      job
      |> Changeset.change(state: state, inserted_at: hours_ago(2))
      |> Repo.update!(force: true)

      assert :ok = sync(ctx.integration)
      assert [%{id: id}] = Repo.all(where(Oban.Job, worker: ^job.worker))
      assert id == job.id
    end
  end

  # The read then says that the event stands, which was so when it was made.
  test "keeps the mark of an event Tymeslot deletes while a sync reads it", ctx do
    FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
    FakeGoogleCalendar.forget_reported(ctx.google)

    meeting =
      ctx.meeting
      |> Changeset.change(calendar_path: ctx.other_calendar, seen_calendar_event_id: nil)
      |> Repo.update!()

    FakeGoogleCalendar.after_lookup(ctx.google, ctx.other_calendar, fn ->
      CalendarEventMapping.record_deleted(meeting)
    end)

    assert :ok = sync(ctx.integration)

    assert [_asked] = lookups(ctx.google, ctx.other_calendar)
    assert CalendarEventMapping.deleted?(Repo.reload!(meeting))
  end

  test "asks for no event that a listing has just returned", ctx do
    list =
      Enum.map(ctx.integration.calendar_list, &%{Map.from_struct(&1) | selected: true})

    integration = ctx.integration |> Changeset.change(calendar_list: list) |> Repo.update!()
    FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
    assert :ok = sync(integration)
    FakeGoogleCalendar.forget_reported(ctx.google)
    asked = length(lookups(ctx.google, ctx.other_calendar))

    assert :ok = sync(integration)
    assert length(lookups(ctx.google, ctx.other_calendar)) == asked

    FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)
    assert :ok = sync(integration)
    assert :ok = check()
    assert Repo.reload!(ctx.meeting).status == :cancelled
  end

  # The ids Tymeslot derives from a UID of another form have letters which Google
  # does not use in its own.
  describe "an event whose id is not of Google's own form" do
    setup ctx do
      id = "wxyz234567abcdefghijklmnopqrstuv"
      [{calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      FakeGoogleCalendar.delete(ctx.google, calendar, event["id"])
      FakeGoogleCalendar.put_copy(ctx.google, calendar, %{event | "id" => id})

      %{id: id, calendar: calendar}
    end

    test "is changed and deleted with its booking", ctx do
      meeting = ctx.meeting |> Changeset.change(provider_event_id: ctx.id) |> Repo.update!()
      reschedule(meeting)

      assert :ok = run(meeting, "update")
      assert [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert event["id"] == ctx.id
      assert starts_at(event) == Repo.reload!(meeting).start_time

      meeting |> Repo.reload!() |> Changeset.change(status: :cancelled) |> Repo.update!()
      assert :ok = run(meeting, "delete")
      assert FakeGoogleCalendar.live_events(ctx.google) == []
    end

    test "is deleted again when its booking cannot carry it", ctx do
      assert :ok = CalendarEventMapping.discard(ctx.meeting, CreatedEvent.provider_minted(ctx.id))
      assert FakeGoogleCalendar.live_events(ctx.google) == []
    end
  end

  describe "a change made before a sync has heard of the move" do
    setup ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
      :ok
    end

    test "moves the event in the calendar it is in now, and writes no second one", ctx do
      reschedule(ctx.meeting)

      assert :ok = run(ctx.meeting, "update")

      assert [{calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar
      meeting = Repo.reload!(ctx.meeting)
      assert starts_at(event) == meeting.start_time
      assert meeting.calendar_path == ctx.other_calendar

      # The sync then finds the booking where its event is.
      assert :ok = sync(ctx.integration)
      assert Repo.reload!(meeting).status == ctx.meeting.status
    end

    test "is made again, and writes no second event, when a calendar gives no answer", ctx do
      reschedule(ctx.meeting)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)

      refute run(ctx.meeting, "update") == :ok
      assert [{calendar, _event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)

      assert :ok = run(ctx.meeting, "update")
      assert [{^calendar, _event}] = FakeGoogleCalendar.live_events(ctx.google)
    end

    test "writes the event anew when it was deleted after the move", ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, ctx.meeting.provider_event_id)
      reschedule(ctx.meeting)

      assert :ok = run(ctx.meeting, "update")

      assert [{calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.booking_calendar
      assert Repo.reload!(ctx.meeting).provider_event_id == event["id"]
    end

    test "deletes the event of a cancelled booking where it is", ctx do
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = run(ctx.meeting, "delete")
      assert FakeGoogleCalendar.live_events(ctx.google) == []
    end

    test "deletes no guest's copy of the event of a cancelled booking", ctx do
      [{_calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      shared = FakeGoogleCalendar.share_calendar(ctx.google)
      FakeGoogleCalendar.put_copy(ctx.google, shared, event)
      FakeGoogleCalendar.delete(ctx.google, ctx.other_calendar, event["id"])
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = run(ctx.meeting, "delete")
      assert [{^shared, _event}] = FakeGoogleCalendar.live_events(ctx.google)
    end
  end

  describe "the event of a cancelled booking its host deleted" do
    setup ctx do
      FakeGoogleCalendar.delete(ctx.google, ctx.booking_calendar, ctx.meeting.provider_event_id)
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()
      :ok
    end

    # Nobody is to be told that an event already gone could not be deleted.
    test "is done with though another calendar refuses to say", ctx do
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 403)

      assert :ok = run(ctx.meeting, "delete")
      refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is known to be deleted when every calendar says that it has none", ctx do
      assert :ok = run(ctx.meeting, "delete")
      assert CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
    end

    test "is asked about again when another calendar gives no answer", ctx do
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
      refute run(ctx.meeting, "delete") == :ok

      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)
      assert :ok = run(ctx.meeting, "delete")
    end
  end

  # The request deletes the event, and the new time writes it again.
  describe "a booking whose host asked for a new time" do
    test "has no second event written when nothing proves the first deleted", ctx do
      FakeGoogleCalendar.move(ctx.google, ctx.meeting.provider_event_id)
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 403)

      assert :ok = RescheduleRequest.send_reschedule_request(ctx.meeting)
      assert :ok = run(ctx.meeting, "delete")

      ctx.meeting
      |> Repo.reload!()
      |> Changeset.change(reschedule_requested_at: nil)
      |> Repo.update!()
      |> reschedule()

      refute run(ctx.meeting, "update") == :ok
      assert [{calendar, _event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert calendar == ctx.other_calendar

      # The calendar can be searched again, and the event is found there.
      FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)
      assert :ok = run(ctx.meeting, "update")
      assert [{^calendar, event}] = FakeGoogleCalendar.live_events(ctx.google)
      assert starts_at(event) == Repo.reload!(ctx.meeting).start_time
    end
  end

  defp sync(integration), do: integration |> reload() |> SyncCycle.run()

  defp check(opts \\ []) do
    assert [job] = all_enqueued(worker: CheckGoogleBookingWorker)
    result = perform_job(CheckGoogleBookingWorker, job.args, opts)
    unless match?({:snooze, _seconds}, result), do: Repo.delete!(job)
    result
  end

  # A check left by a sync that one calendar did not answer, ready to run now that
  # it does.
  defp check_queued_by_sync(ctx) do
    FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, 503)
    assert :ok = sync(ctx.integration)
    FakeGoogleCalendar.fail_lookups(ctx.google, ctx.other_calendar, nil)
    &check/0
  end

  defp lookups(google, calendar) do
    for {:get, ["calendars", ^calendar, "events", _id]} = asked <-
          FakeGoogleCalendar.requests(google),
        do: asked
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)

  defp reload(integration) do
    {:ok, loaded} = CalendarIntegrationQueries.get(integration.id)
    loaded
  end

  defp reschedule(meeting) do
    meeting
    |> Changeset.change(
      start_time: DateTime.add(meeting.start_time, 3600, :second),
      end_time: DateTime.add(meeting.end_time, 3600, :second)
    )
    |> Repo.update!()
  end

  # The guest's new time, written to the event by a job that has finished.
  defp reschedule_in_calendar(meeting) do
    reschedule(meeting)
    assert :ok = run(meeting, "update")

    %{"meeting_id" => meeting.id, "action" => "update"}
    |> CalendarEventWorker.new()
    |> Changeset.change(state: "completed", completed_at: DateTime.utc_now())
    |> Repo.insert!()
  end

  defp starts_at(event) do
    {:ok, start, _offset} = DateTime.from_iso8601(event["start"]["dateTime"])
    DateTime.truncate(start, :second)
  end

  defp run(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})
end
