defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.MissingBookingsTest do
  @moduledoc """
  What a CalDAV sync does with a booking whose event is missing from its
  calendar: cancelled when the event is gone from the whole account and stays
  gone, kept when it was moved, and asked about again when the account cannot
  say.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Clock
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @booking booking_uid()
  @unselected unselected()

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  describe "a full listing the event is missing from" do
    test "cancels the booking and tells the guest when no calendar has the event" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{})

      sync_until_settled(integration)

      assert_cancelled(meeting)
      refute @booking in cached_uids(integration)
      assert_searched([path1(), path2(), @unselected])
    end

    # A client may move an event by deleting it and creating it again.
    test "keeps a booking whose event is in no calendar at first and then in another" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{})

      assert {:snooze, wait} = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      assert tokens(integration) == %{path1() => "old", path2() => "new"}

      later(wait)
      serve(%{resources: %{@unselected => [moved_to(@unselected, meeting)]}})
      assert :ok = sync(integration)

      assert_kept(meeting, @unselected)
      assert tokens(integration)[path1()] == "new"
    end

    test "does not cancel at a second sync that follows too soon" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{})

      assert {:snooze, _wait} = sync(integration)
      later(30)
      assert {:snooze, _wait} = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
    end

    test "starts the wait again for an event that turned up in between" do
      integration = integration(3)
      meeting = booking(integration, path1())
      unmoved = {"#{path1()}#{@booking}.ics", ical_at(@booking, meeting.start_time)}

      serve(%{})
      assert {:snooze, wait} = sync(integration)
      later(wait)

      serve(%{resources: %{path1() => [unmoved]}})
      assert :ok = sync(integration)
      later(wait)

      serve(%{})
      assert {:snooze, _wait} = sync(integration)
      assert_kept(meeting, path1())
    end

    # The poll takes over, or a server that never answers would be asked at
    # twice the pace for days.
    test "is checked again early once per job" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 503}})

      args = %{"calendar_integration_id" => integration.id}
      assert {:snooze, wait} = perform_job(SyncCalDavCalendarWorker, args)
      later(wait)
      assert :ok = perform_job(SyncCalDavCalendarWorker, args, meta: %{"snoozed" => 1})

      assert_kept(meeting, path1())
    end

    # Every calendar was read, whatever became of the missing booking.
    test "ends the record of a refused calendar with its check left outstanding" do
      integration = integration(3)
      booking(integration, path1())
      integration |> Changeset.change(reads_refused_calendar_id: path2()) |> Repo.update!()
      serve(%{failing: %{@unselected => 503}})

      args = %{"calendar_integration_id" => integration.id}
      assert :ok = perform_job(SyncCalDavCalendarWorker, args, meta: %{"snoozed" => 1})

      assert Repo.reload!(integration).reads_refused_calendar_id == nil
    end

    test "is not repeated in full by the next sweep for a check left outstanding" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{})

      assert {:snooze, wait} = sync(integration, %{"force_full_fetch" => true})

      assert_kept(meeting, path1())
      synced = Repo.reload!(integration)
      refute SyncSchedule.full_fetch_due?(synced, DateTime.utc_now())
      # No stored CTag can hide the missing event from the syncs that follow.
      assert synced.caldav_sync_tokens == %{}

      later(wait)
      assert :ok = sync(integration)
      assert_cancelled(meeting)
    end

    test "stops asking a slow server after a while, and asks again in the next run" do
      integration = integration(2)
      uids = for n <- 1..5, do: "booking-#{n}@test"

      meetings =
        for {uid, days_ahead} <- Enum.with_index(uids, 30),
            do: booking(integration, path1(), uid, days_ahead)

      others = for n <- 1..5, do: "other-#{n}@test"
      insert_confirmed_events(integration, path1(), others)

      serve(%{
        resources: %{path1() => Enum.map(others, &resource(path1(), &1))},
        on_report: fn -> later(70) end
      })

      freeze_clock(Clock.utc_now())
      assert {:snooze, _wait} = sync(integration)

      # Two of the first booking's three calendars, and no other booking.
      assert length(searches()) == 2
      assert Enum.reject(meetings, &(Repo.reload!(&1).status == :confirmed)) == []
      assert Enum.reject(uids, &(&1 in cached_uids(integration))) == []
      assert tokens(integration)[path1()] == "old"
    end

    test "keeps a booking moved to a calendar read after its old one" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{resources: %{path2() => [moved_to(path2(), meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, path2())
      assert cached_href(integration, @booking) == "#{path2()}moved.ics"
    end

    test "keeps a booking moved to a calendar read before its old one" do
      integration = integration(3)
      meeting = booking(integration, path2())
      serve(%{resources: %{path1() => [moved_to(path1(), meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert cached_href(integration, @booking) == "#{path1()}moved.ics"
    end

    # A copy of the event in a second calendar is no move.
    test "leaves a booking where it is while its own calendar still has the event" do
      integration = integration(3)
      meeting = booking(integration, path2())

      unmoved = {"#{path2()}#{@booking}.ics", ical_at(@booking, meeting.start_time)}

      serve(%{resources: %{path1() => [moved_to(path1(), meeting)], path2() => [unmoved]}})

      assert :ok = sync(integration)
      assert_kept(meeting, path2())
    end

    test "leaves a booking where it is while its own calendar does not answer" do
      integration = integration(1)
      meeting = booking(integration, path2())
      moved = moved_to(path1(), meeting)
      arrival = %{resources: %{path1() => [moved]}, deltas: %{path1() => %{changed: [moved]}}}
      serve(Map.put(arrival, :failing, %{path2() => 503}))

      assert :ok = sync(integration)
      assert_kept(meeting, path2())
      assert cached_href(integration, @booking) == "#{path2()}#{@booking}.ics"

      serve(arrival)
      assert :ok = sync(integration)
      assert_kept(meeting, path1())
      assert cached_href(integration, @booking) == "#{path1()}moved.ics"
    end

    test "stops asking a slow server which of the arrived events were moved" do
      integration = integration(1)
      uids = for n <- 1..5, do: "booking-#{n}@test"

      meetings =
        for {uid, days_ahead} <- Enum.with_index(uids, 30),
            do: booking(integration, path2(), uid, days_ahead)

      moved = for m <- meetings, do: {"#{path1()}#{m.calendar_uid}.ics", ical_of(m)}

      serve(%{
        resources: %{path1() => moved},
        deltas: %{path1() => %{changed: moved}},
        on_report: fn -> later(70) end
      })

      freeze_clock(Clock.utc_now())
      assert :ok = sync(integration)

      assert length(searches()) == 2
      paths = Enum.map(meetings, &Repo.reload!(&1).calendar_path)
      assert Enum.frequencies(paths) == %{path1() => 2, path2() => 3}
    end

    test "cancels nothing when the event stands somewhere but cannot be read" do
      integration = integration(3)
      meeting = booking(integration, path1())
      {href, ical} = moved_to(@unselected, meeting)
      unreadable = String.replace(ical, ~r/DTSTART:.*/, "DTSTART:garbage")
      serve(%{resources: %{@unselected => [{href, unreadable}]}})

      assert {:snooze, wait} = sync(integration)
      later(wait)
      assert {:snooze, _wait} = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "old"
    end

    test "keeps a booking of which only another person's calendar has a copy, where it is" do
      integration = integration(3, calendar_list: with_colleague())
      meeting = booking(integration, path1())
      serve(%{resources: %{@unselected => [moved_to(@unselected, meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      refute @booking in cached_uids(integration)
    end

    test "finds the host's own event before another person's copy" do
      integration = integration(3, calendar_list: with_colleague(path2()))
      meeting = booking(integration, path1())

      serve(%{
        resources: %{
          path2() => [moved_to(path2(), meeting)],
          @unselected => [moved_to(@unselected, meeting)]
        }
      })

      assert :ok = sync(integration)
      assert_kept(meeting, @unselected)
    end

    test "tells the host of a time changed along with a move to a calendar not synced" do
      integration = integration(3)
      meeting = booking(integration, path1())
      later = DateTime.add(meeting.start_time, 2, :hour)

      serve(%{
        resources: %{@unselected => [moved_to(@unselected, %{meeting | start_time: later})]}
      })

      assert :ok = sync(integration)

      assert %{
               status: :confirmed,
               calendar_path: @unselected,
               calendar_sync_status: :externally_modified
             } = Repo.reload!(meeting)
    end

    test "keeps a booking moved to a listed calendar that is not synced, and follows it" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve(%{resources: %{@unselected => [moved_to(@unselected, meeting)]}})

      assert :ok = sync(integration)

      assert_kept(meeting, @unselected)
      refute @booking in cached_uids(integration)
    end

    # The path would resolve to nothing, and the next change to the booking
    # fail with it.
    test "keeps a booking moved to a calendar the integration does not list, path and all" do
      integration = integration(3, calendar_list: listed([path1(), path2()]))
      meeting = booking(integration, path1())
      serve(%{resources: %{@unselected => [moved_to(@unselected, meeting)]}})

      assert :ok = sync(integration)
      assert_kept(meeting, path1())
    end

    test "keeps the booking, its row and the CTag while a lookup fails, then cancels it" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 503}})

      assert {:snooze, wait} = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      # The walk went on to the second calendar.
      assert "stays-#{path2()}" in cached_uids(integration)
      assert tokens(integration) == %{path1() => "old", path2() => "new"}
      assert sync_failures(integration) == 0

      later(wait)
      serve(%{})
      assert :ok = sync(integration)

      assert_cancelled(meeting)
      refute @booking in cached_uids(integration)
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "keeps the booking, tells the host and finishes when the server refuses a lookup" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 403}})

      # The event may be on its way to another calendar, so nobody is told yet.
      assert {:snooze, wait} = sync(integration)
      assert_kept(meeting, path1())

      later(wait)
      assert :ok = sync(integration)

      assert_kept_and_host_told(meeting, path1())
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end

    # A 404 to the listing of the calendars is no answer about the event.
    test "keeps the booking and tells the host when the account's calendars cannot be listed" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{:discovery => 404}})

      sync_until_settled(integration)

      assert_kept_and_host_told(meeting, path1())
      assert tokens(integration)[path1()] == "new"
    end

    test "tells the host once of an event that is listed again and then missing again" do
      integration = integration(3)
      meeting = booking(integration, path1())
      unmoved = {"#{path1()}#{@booking}.ics", ical_of(meeting)}
      serve(%{failing: %{@unselected => 403}})
      sync_until_settled(integration)

      serve(%{resources: %{path1() => [unmoved]}})
      assert :ok = sync(integration)
      assert @booking in cached_uids(integration)

      # Long after the first notice went out.
      Repo.update_all(from(j in Oban.Job, where: j.worker == ^inspect(EmailWorker)),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -2, :day)]
      )

      serve(%{failing: %{@unselected => 403}})
      sync_until_settled(integration)

      refute @booking in cached_uids(integration)
      assert_kept_and_host_told(meeting, path1())
    end

    test "finishes when the notice to the host cannot be queued" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 403}})
      JobRefusal.refuse_inserts(JobRefusal.worker(EmailWorker))

      sync_until_settled(integration)

      assert_kept(meeting, path1())
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end

    test "gives up a lookup that has failed for days, keeps the booking and tells the host" do
      integration = integration(2)
      meeting = booking(integration, path1())
      serve(%{failing: %{@unselected => 503}})

      # The first lookup is not the last, however long ago the last sync was.
      confirmed_days_ago(integration, 4)
      assert {:snooze, _wait} = sync(integration)
      assert @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "old"

      assert_kept(meeting, path1())

      missing_for_days(integration, 4)
      assert :ok = sync(integration)

      assert_kept_and_host_told(meeting, path1())
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end

    test "looks up a limited number per run and gets through the rest in the next ones" do
      integration = integration(2)
      uids = for n <- 1..25, do: "booking-#{n}@test"

      meetings =
        for {uid, days_ahead} <- Enum.with_index(uids, 30),
            do: booking(integration, path1(), uid, days_ahead)

      others = for n <- 1..25, do: "other-#{n}@test"
      insert_confirmed_events(integration, path1(), others)
      serve(%{resources: %{path1() => Enum.map(others, &resource(path1(), &1))}})

      # The ones not looked up are recorded missing too, so that each lookup
      # after the wait settles its booking.
      assert {:snooze, wait} = sync(integration)
      assert length(Enum.uniq(searches())) == 20
      later(wait)

      assert {:snooze, _wait} = sync(integration)

      assert Enum.count(meetings, &(Repo.reload!(&1).status == :cancelled)) == 20
      assert Enum.count(uids, &(&1 in cached_uids(integration))) == 5
      assert tokens(integration)[path1()] == "old"

      assert :ok = sync(integration)

      assert Enum.reject(meetings, &(Repo.reload!(&1).status == :cancelled)) == []
      assert tokens(integration)[path1()] == "new"
    end

    test "keeps the row of an event that was linked to a booking during the lookups" do
      integration = integration(2)
      asked = booking(integration, path1())
      insert_confirmed_events(integration, path1(), ["linked-late@test"])

      serve(%{resources: %{path1() => [resource(path1(), "linked-late@test")]}})
      assert {:snooze, wait} = sync(integration)
      later(wait)

      ReqTest.stub(:tymeslot_http, fn conn ->
        unless Repo.exists?(from m in "meetings", where: m.calendar_uid == "linked-late@test") do
          if conn.request_path == @unselected,
            do: meeting(integration, path1(), "linked-late@test", 40)
        end

        CalDAVAccountStub.serve(conn, account(%{}))
      end)

      assert {:snooze, wait} = sync(integration)

      assert_cancelled(asked)
      assert "linked-late@test" in cached_uids(integration)
      assert tokens(integration)[path1()] == "old"

      later(wait)
      assert :ok = sync(integration)
      refute "linked-late@test" in cached_uids(integration)
    end

    test "reports another calendar's failure rather than the outstanding check" do
      integration = integration(3)
      insert_confirmed_events(integration, path1(), ["a@test", "b@test"])
      meeting = booking(integration, path2())

      serve(%{resources: %{path1() => []}, failing: %{@unselected => 503}})

      assert {:discard, reason} = sync(integration)
      assert reason =~ "circuit breaker"
      assert_kept(meeting, path2())
      assert @booking in cached_uids(integration)
    end
  end

  describe "a missing event beside a calendar that cannot be read" do
    test "is checked again early, and the refusal reported all the same" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve_refusing(path2())

      assert {:snooze, wait} = sync(integration)
      assert Repo.reload!(integration).reads_refused_calendar_id == path2()
      refute_enqueued(worker: EmailWorker, args: event_gone(meeting))
      assert @booking in cached_uids(integration)

      later(wait)
      assert :ok = sync(integration)

      # The refused calendar may hold the event, so its host is asked.
      assert_enqueued(worker: EmailWorker, args: event_gone(meeting))
      refute @booking in cached_uids(integration)
      assert Repo.reload!(integration).sync_error =~ "refused access to the calendar"
    end

    test "is left to the poll by the repeat, which reports the refusal" do
      integration = integration(3)
      meeting = booking(integration, path1())
      serve_refusing(path2())

      args = %{"calendar_integration_id" => integration.id}
      assert :ok = perform_job(SyncCalDavCalendarWorker, args, meta: %{"snoozed" => 1})

      refute_enqueued(worker: EmailWorker, args: event_gone(meeting))
      assert @booking in cached_uids(integration)
      assert Repo.reload!(integration).sync_error =~ "refused access to the calendar"
    end

    test "is checked again early when that calendar is shared as busy times only" do
      [first, second, third] = listed([path1(), path2(), @unselected])
      busy_only = Map.put(second, :free_busy_only, true)
      integration = integration(3, calendar_list: [first, busy_only, third])
      meeting = booking(integration, path1())
      serve_refusing(path2())

      assert {:snooze, wait} = sync(integration)
      assert @booking in cached_uids(integration)

      later(wait)
      assert {:discard, reason} = sync(integration)

      assert reason =~ "busy times only"
      assert_enqueued(worker: EmailWorker, args: event_gone(meeting))
      refute @booking in cached_uids(integration)
    end

    defp event_gone(meeting),
      do: %{"action" => "send_external_booking_change", "meeting_id" => meeting.id}

    # `serve/1`, but for the calendar at `path`, which refuses every request.
    defp serve_refusing(path) do
      account = account(%{})

      ReqTest.stub(:tymeslot_http, fn conn ->
        if conn.request_path == path,
          do: Conn.send_resp(conn, 403, ""),
          else: CalDAVAccountStub.serve(conn, account)
      end)
    end
  end

  describe "a delta that reports the event deleted" do
    test "cancels the booking and tells the guest when no calendar has the event" do
      integration = integration(1)
      meeting = booking(integration, path1())
      # The server is free to spell the href its own way.
      serve(%{
        deltas: %{path1() => %{deleted: ["https://dav.example.com#{path1()}booking%40test.ics"]}}
      })

      assert {:snooze, wait} = sync(integration)
      assert_kept(meeting, path1())
      assert tokens(integration)[path1()] == "old"

      later(wait)
      assert :ok = sync(integration)

      assert_cancelled(meeting)
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end

    test "keeps a booking moved to another calendar" do
      integration = integration(1)
      meeting = booking(integration, path1())

      serve(%{
        resources: %{path2() => [moved_to(path2(), meeting)]},
        deltas: %{path1() => deleted(), path2() => %{changed: [moved_to(path2(), meeting)]}}
      })

      assert :ok = sync(integration)

      assert_kept(meeting, path2())
      assert cached_href(integration, @booking) == "#{path2()}moved.ics"
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "follows a booking moved to a calendar whose delta is read first" do
      integration = integration(1)
      meeting = booking(integration, path2())

      serve(%{
        resources: %{path1() => [moved_to(path1(), meeting)]},
        deltas: %{
          path1() => %{changed: [moved_to(path1(), meeting)]},
          path2() => %{deleted: ["#{path2()}#{@booking}.ics"]}
        }
      })

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    test "keeps a booking deleted and recreated in one delta, without a lookup" do
      integration = integration(1)
      meeting = booking(integration, path1())
      serve(%{deltas: %{path1() => Map.put(deleted(), :changed, [moved_to(path1(), meeting)])}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert cached_href(integration, @booking) == "#{path1()}moved.ics"
      refute_received {:dav_report, _path, _uid}
    end

    test "keeps a booking recreated as a series in one delta, without a lookup" do
      integration = integration(1)
      meeting = booking(integration, path1())

      # A queued edit keeps the row under the bare UID and the old href.
      Repo.update_all(ProviderCalendarEventSchema, set: [sync_state: "failed"])

      {href, ical} = moved_to(path1(), meeting)
      series = String.replace(ical, "SUMMARY:", "RRULE:FREQ=WEEKLY;COUNT=3\nSUMMARY:")
      serve(%{deltas: %{path1() => Map.put(deleted(), :changed, [{href, series}])}})

      assert :ok = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      assert Enum.any?(cached_uids(integration), &String.starts_with?(&1, @booking <> "_"))
      refute_received {:dav_report, _path, _uid}
    end

    test "holds the token while a lookup fails, applies the rest, and cancels once answered" do
      integration = integration(1)
      meeting = booking(integration, path1())
      insert_confirmed_events(integration, path1(), ["unlinked@test"])

      deltas = %{
        path1() => %{
          changed: [resource(path1(), "new@test")],
          deleted: ["#{path1()}#{@booking}.ics", "#{path1()}unlinked@test.ics"]
        }
      }

      serve(%{deltas: deltas, failing: %{path2() => 503}})
      assert {:snooze, wait} = sync(integration)

      assert_kept(meeting, path1())
      assert @booking in cached_uids(integration)
      assert "new@test" in cached_uids(integration)
      # The calendar that failed may hold a copy of the other event too.
      assert "unlinked@test" in cached_uids(integration)
      assert tokens(integration) == %{path1() => "old", path2() => "new"}

      later(wait)
      serve(%{deltas: deltas})
      assert :ok = sync(integration)

      assert_cancelled(meeting)
      refute "unlinked@test" in cached_uids(integration)
      assert tokens(integration) == %{path1() => "new", path2() => "new"}
    end

    # The other calendar shown is still asked for a copy of its own to show.
    test "searches the account for no unlinked event, nor for a booking that is over" do
      integration = integration(1)
      over = booking(integration, path1())
      yesterday = DateTime.add(DateTime.utc_now(:second), -1, :day)

      over
      |> Changeset.change(
        start_time: DateTime.add(yesterday, -1, :hour),
        end_time: yesterday
      )
      |> Repo.update!()

      insert_confirmed_events(integration, path1(), ["unlinked@test"])

      serve(%{
        deltas: %{
          path1() => %{deleted: ["#{path1()}#{@booking}.ics", "#{path1()}unlinked@test.ics"]}
        }
      })

      assert :ok = sync(integration)

      assert_kept(over, path1())
      assert cached_uids(integration) == ["stays-#{path2()}", "stays-#{path1()}"]
      refute_received {:dav_report, @unselected, _uid}
    end
  end
end
