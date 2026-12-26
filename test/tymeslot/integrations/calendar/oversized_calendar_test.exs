defmodule Tymeslot.Integrations.Calendar.OversizedCalendarTest do
  @moduledoc """
  A calendar written to grow: a few lines of repeating events that come to far
  more once every occurrence is written out. Wherever one is read it is
  refused as a failed read, which leaves what is cached alone and offers no
  time as free.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :availability
  @moduletag :integration
  @moduletag :capture_log

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExternalCalendarHelpers

  alias Ecto.Changeset
  alias Req.Test, as: ReqTest
  alias Tymeslot.Availability.Cache
  alias Tymeslot.Availability.Offer
  alias Tymeslot.CalendarGrid.IcsImport
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.SyncCalDavCalendarWorker
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @first ~D[2015-01-01]

  describe "one read" do
    defp expand(document, days) do
      {:ok, raw} = ICalParser.parse(document)
      start = DateTime.new!(~D[2026-06-01], ~T[00:00:00])
      ICalNormaliser.expand_occurrences(raw, start, DateTime.add(start, days, :day))
    end

    # 1,400 days of 107 series are 149,800 occurrences and, the range's own
    # ends counted, no more than the 150,000 a read may come to.
    test "takes many occurrences, and none of them once they are too many" do
      assert {:ok, occurrences} = 107 |> daily() |> document() |> expand(1_400)
      assert length(occurrences) in 149_800..150_000

      assert 110 |> daily() |> document() |> expand(1_400) == {:error, :response_too_large}
    end

    # Every occurrence is stored with all its event says.
    test "is refused for few occurrences that each say much" do
      assert {:ok, _occurrences} = 2 |> daily() |> document() |> expand(1_400)
      assert 2 |> bulky() |> document() |> expand(1_400) == {:error, :response_too_large}
    end

    # And with the document of its CalDAV resource.
    test "is refused for few occurrences that each come with a large document" do
      {:ok, raw} = 1 |> daily() |> document() |> ICalParser.parse()
      start = DateTime.new!(~D[2026-06-01], ~T[00:00:00])

      expand = fn bytes ->
        raw
        |> Enum.map(&Map.put(&1, :raw_ical, String.duplicate("x", bytes)))
        |> ICalNormaliser.expand_occurrences(start, DateTime.add(start, 1_400, :day))
      end

      assert {:ok, _occurrences} = expand.(600_000)
      assert expand.(2_000_000) == {:error, :response_too_large}
    end

    # Neither comes to a single occurrence, and following either takes minutes.
    test "is refused for rules that take too long to follow, before any is" do
      every_day = "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR,SA,SU;COUNT=9999999"
      no_day = "RRULE:FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30;COUNT=9"

      for {rule, count} <- [{every_day, 30}, {no_day, 1_500}] do
        document = document(for n <- 1..count, do: event("old-#{n}", [rule], "00010101T090000Z"))

        assert {microseconds, {:error, :response_too_large}} =
                 :timer.tc(fn -> expand(document, 7) end)

        assert microseconds < 5_000_000
      end
    end

    # A calendar kept for ten years, each of whose series ends by a `COUNT` but
    # for the birthdays in it.
    test "takes the many series of a calendar kept for years" do
      ten_years_ago = "20160531T090000Z"
      workdays = "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;COUNT="

      old =
        for {name, count, rule} <- [
              {"weekly", 300, "RRULE:FREQ=WEEKLY;COUNT=520"},
              {"workdays", 100, workdays <> "2600"},
              {"daily", 1_000, "RRULE:FREQ=DAILY;COUNT=5"},
              {"monthly", 200, "RRULE:FREQ=MONTHLY;BYDAY=2TU;COUNT=12"},
              {"birthday", 1_500, "RRULE:FREQ=YEARLY;BYMONTH=5;BYMONTHDAY=31"}
            ],
            n <- 1..count,
            do: event("#{name}-#{n}", [rule], ten_years_ago)

      running = event("running", [workdays <> "2620"], ten_years_ago)

      assert {:ok, occurrences} = [running | old] |> document() |> expand(1_096)
      assert Enum.count(occurrences, &(&1.uid == "running")) == 11
      assert Enum.count(occurrences, &(&1.uid == "birthday-1")) == 3
      assert length(occurrences) == 11 + 3 * 1_500
    end

    test "counts no event that does not repeat, however many there are" do
      one_offs = for n <- 1..5_000, do: event("one-off-#{n}", [])

      assert {:ok, events} = one_offs |> document() |> expand(1_400)
      assert length(events) == 5_000
    end

    test "is refused whole by the normaliser too" do
      {:ok, raw} = 3 |> bulky() |> document() |> ICalParser.parse()

      context = %{
        calendar_integration_id: 1,
        provider_calendar_id: "/cal/",
        synced_at: DateTime.utc_now(),
        expansion_range: Sync.booking_window()
      }

      assert ICalNormaliser.normalise_events(raw, context, :caldav) ==
               {:error, :response_too_large}

      assert ICalNormaliser.normalise_with_skipped(raw, context, :caldav) ==
               {:error, :response_too_large}
    end
  end

  describe "a subscribed feed" do
    setup do
      host = external_calendar_host(timezone: "Etc/UTC")
      %{host: host, integration: connect_calendar(host, :feed, document([meeting(host.date)]))}
    end

    test "that grows past the limit keeps the events it had, and says why", ctx do
      serve_calendar(:feed, document(bulky(3)))

      assert {:discard, _too_large} = sync_feed(ctx.integration)
      assert_kept(ctx)
    end

    test "that would take too long to follow keeps the events it had, and says why", ctx do
      rule = "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR,SA,SU;COUNT=9999999"
      old = for n <- 1..3, do: event("old-#{n}", [rule], "00010101T090000Z")
      serve_calendar(:feed, document([meeting(ctx.host.date) | old]))

      assert {:discard, _too_large} = sync_feed(ctx.integration)
      assert_kept(ctx)
    end

    # The backstop, reached here by a limit far below what a feed may take.
    test "that takes more memory than it may keeps the events it had, and says why", ctx do
      large = for n <- 1..5_000, do: event("one-off-#{n}", [])
      serve_calendar(:feed, document([meeting(ctx.host.date) | large]))

      with_scoped_config(:tymeslot, :ics_feed_max_heap_bytes, 8_000_000)
      assert {:discard, _too_large} = sync_feed(ctx.integration)
      assert_kept(ctx)

      with_scoped_config(:tymeslot, :ics_feed_max_heap_bytes, 2_000_000_000)
      assert :ok = sync_feed(ctx.integration)
      assert Repo.reload!(ctx.integration).sync_error == nil
    end

    test "that takes longer than it may keeps the events it had, and is not tried again", ctx do
      ReqTest.stub(:tymeslot_http, fn _conn -> Process.sleep(:infinity) end)
      with_scoped_config(:tymeslot, :ics_feed_max_run_ms, 100)

      assert {:discard, reason} = sync_feed(ctx.integration)
      assert SyncIcsCalendarWorker.expected_outcome?(reason)
      assert_kept(ctx, "took too long")
    end

    defp assert_kept(%{host: host, integration: integration}, says \\ "too large") do
      assert cached_uids(integration) == ["meeting"]
      assert Repo.reload!(integration).sync_error =~ says

      assert "2:00 PM" in offered_slots(host, host.date)
      refute "1:00 PM" in offered_slots(host, host.date)
      assert {:error, _taken} = book_slot(host, host.date, "1:00 PM")
    end
  end

  describe "a CalDAV calendar" do
    setup do
      %{host: external_calendar_host(timezone: "Etc/UTC")}
    end

    # Every event is marked free, so a page that read them would offer the day.
    test "too large to read offers no time as free", %{host: host} do
      connect_calendar(host, :caldav, 3 |> daily(["TRANSP:TRANSPARENT"]) |> document())
      assert "1:00 PM" in offered_slots(host, host.date)

      Cache.invalidate_for_user(host.user.id)

      # Every occurrence comes with the 4 MB document they all share.
      said = "DESCRIPTION:" <> String.duplicate("x", 100_000)
      serve_calendar(:caldav, 40 |> daily(["TRANSP:TRANSPARENT", said]) |> document())

      request = %{profile: host.profile, user_timezone: "Etc/UTC", meeting_type: nil}

      assert Offer.slots_for_date(request, Date.to_iso8601(host.date), "30min") ==
               {:error, :all_calendars_unavailable}
    end

    for {name, tier, token} <- [{"a full listing", 2, "ctag-1"}, {"a delta", 1, "token-1"}] do
      test "that grows past the limit in #{name} keeps its events and its place", %{host: host} do
        integration = connect_calendar(host, :caldav, [])

        {:ok, integration} =
          integration
          |> Changeset.change(
            caldav_sync_tier: unquote(tier),
            caldav_sync_tokens: %{caldav_path() => unquote(token)},
            caldav_sync_timezone: "Etc/UTC",
            last_full_sync_at: DateTime.utc_now(:second)
          )
          |> Repo.update()

        cached = cache_meeting(integration, host.date)

        resources =
          for {vevent, n} <- Enum.with_index(bulky(3)),
              do: {"#{caldav_path()}#{n}.ics", document([vevent])}

        account = %{
          calendars: [caldav_path()],
          resources: %{caldav_path() => resources},
          tokens: %{caldav_path() => "next"},
          deltas: %{caldav_path() => %{changed: resources, deleted: [cached.provider_event_id]}}
        }

        ReqTest.stub(:tymeslot_http, &CalDAVAccountStub.serve(&1, account))

        assert {:discard, reason} =
                 perform_job(SyncCalDavCalendarWorker, %{
                   "calendar_integration_id" => integration.id
                 })

        assert reason =~ "more data than Tymeslot can process"
        assert cached_uids(integration) == ["meeting"]
        assert Repo.reload!(integration).caldav_sync_tokens == %{caldav_path() => unquote(token)}
      end
    end

    for {name, tier, token} <- [{"a full listing", 2, "ctag-1"}, {"a delta", 1, "token-1"}] do
      test "too large to read in #{name} does not keep the calendars after it from syncing",
           %{host: host} do
        after_it = "/calendars/host/work/"
        paths = [caldav_path(), after_it]
        tokens = Map.new(paths, &{&1, unquote(token)})

        integration =
          host
          |> connect_calendar(:caldav, [])
          |> Changeset.change(
            calendar_paths: paths,
            calendar_list: Enum.map(paths, &%{id: &1, path: &1, name: &1, selected: true}),
            caldav_sync_tier: unquote(tier),
            caldav_sync_tokens: tokens,
            caldav_sync_timezone: "Etc/UTC",
            last_full_sync_at: DateTime.utc_now(:second)
          )
          |> Repo.update!()

        resources = %{
          caldav_path() => [{caldav_path() <> "bulky.ics", document(bulky(3))}],
          after_it => [{after_it <> "meeting.ics", document([meeting(host.date)])}]
        }

        account = %{
          calendars: paths,
          resources: resources,
          tokens: Map.new(paths, &{&1, "next"}),
          deltas: Map.new(resources, fn {path, held} -> {path, %{changed: held, deleted: []}} end)
        }

        ReqTest.stub(:tymeslot_http, &CalDAVAccountStub.serve(&1, account))

        assert {:discard, reason} =
                 perform_job(SyncCalDavCalendarWorker, %{
                   "calendar_integration_id" => integration.id
                 })

        assert reason =~ "more data than Tymeslot can process"
        assert cached_uids(integration) == ["meeting"]

        assert Repo.reload!(integration).caldav_sync_tokens == %{
                 caldav_path() => unquote(token),
                 after_it => "next"
               }
      end
    end

    defp cache_meeting(integration, date) do
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "caldav",
        provider_calendar_id: caldav_path(),
        provider_event_id: caldav_path() <> "meeting.ics",
        uid: "meeting",
        start_at: DateTime.new!(date, ~T[13:00:00]),
        end_at: DateTime.new!(date, ~T[13:30:00]),
        synced_at: DateTime.add(DateTime.utc_now(), -1, :day)
      )
    end
  end

  # An import writes a series as one event, so what it comes to is no matter.
  test "an imported file is planned by its events, not by their occurrences" do
    assert {:ok, %{events: events, series: 3}} = IcsImport.plan(document(bulky(3)), "Etc/UTC")
    assert length(events) == 3
  end

  defp cached_uids(integration) do
    now = DateTime.utc_now()

    [integration.id]
    |> ProviderCalendarEventQueries.list_for_range(
      DateTime.add(now, -30, :day),
      DateTime.add(now, 60, :day)
    )
    |> Enum.map(& &1.uid)
  end

  defp meeting(date) do
    event("meeting", [], "#{Date.to_iso8601(date, :basic)}T130000Z")
  end

  defp daily(count, lines \\ []),
    do: for(n <- 1..count, do: event("daily-#{n}", ["RRULE:FREQ=DAILY" | lines]))

  # Series that each say close to a megabyte.
  defp bulky(count),
    do: daily(count, ["DESCRIPTION:" <> String.duplicate("x", 900_000)])

  defp event(uid, lines, start \\ "#{Date.to_iso8601(@first, :basic)}T090000Z") do
    Enum.join(
      ["BEGIN:VEVENT", "UID:#{uid}", "DTSTART:#{start}", "DURATION:PT30M"] ++
        lines ++ ["END:VEVENT"],
      "\r\n"
    )
  end

  defp document(events),
    do: Enum.join(["BEGIN:VCALENDAR", "VERSION:2.0"] ++ events ++ ["END:VCALENDAR"], "\r\n")
end
