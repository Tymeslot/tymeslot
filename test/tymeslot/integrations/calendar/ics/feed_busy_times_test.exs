defmodule Tymeslot.Integrations.Calendar.Ics.FeedBusyTimesTest do
  @moduledoc """
  What the events of a subscribed feed take from the booking page once the
  feed is synced, on the page and on submit, for feeds that depart from what
  the large calendar services publish.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.AvailabilityTestHelpers, only: [first_of_bookable_weekdays: 1]
  import Tymeslot.BusyTimeHelpers

  alias Tymeslot.Availability.Bookability
  alias Tymeslot.Integrations.Calendar.ColourOverrides
  alias Tymeslot.Integrations.Calendar.Ics.Provider
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.ConnectionLabels

  setup :setup_feed_host

  # Tests here read the page up to two days after `date`, which has to be open
  # on each for a time missing there to be an event's doing.
  setup do: %{date: first_of_bookable_weekdays(3)}

  # What the calendar's card tells the host after a sync.
  defp card_notice(%{integration: integration}),
    do: ConnectionLabels.calendar_notice(Repo.reload!(integration), %{status: :healthy})

  defp event(date, uid, lines \\ []) do
    [
      "UID:#{uid}",
      "DTSTART:#{stamp(date, ~T[14:00:00])}",
      "DTEND:#{stamp(date, ~T[15:00:00])}",
      "SUMMARY:#{uid}"
    ] ++ lines
  end

  test "a feed written in lower case blocks its events", %{date: date} = ctx do
    lower_case = """
    begin:vcalendar
    version:2.0
    begin:vevent
    uid:rota@example.com
    dtstart:#{stamp(date, ~T[14:00:00])}
    dtend:#{stamp(date, ~T[15:00:00])}
    summary:Rota
    end:vevent
    end:vcalendar
    """

    assert :ok = sync_feed(ctx, lower_case)

    slots = offered(ctx, date)
    refute "2:00 PM" in slots
    assert "12:00 PM" in slots

    assert {:error, :slot_taken} = book(ctx, date, "14:00")
    assert {:ok, _meeting} = book(ctx, date, "12:00")
  end

  describe "an event that ends on a date alone, the day it starts" do
    for zone <- ["Pacific/Auckland", "America/New_York"],
        {kind, lines} <- [{"single", []}, {"repeating", ["RRULE:FREQ=WEEKLY"]}] do
      test "blocks an hour from its start, #{kind} in #{zone}", %{date: date} = ctx do
        event = date_ended_event(date, unquote(zone), lines: unquote(lines))
        assert :ok = sync_feed(ctx, document([event]))

        # The host's buffer after the hour takes the three o'clock slot too.
        slots = offered(ctx, date)
        refute "2:00 PM" in slots
        refute "3:00 PM" in slots
        assert "12:00 PM" in slots
        assert "3:30 PM" in slots

        assert {:error, :slot_taken} = book(ctx, date, "14:00")
        assert {:ok, _meeting} = book(ctx, date, "16:00")
      end
    end
  end

  describe "an event whose start cannot be read" do
    @unreadable ["UID:broken", "DTSTART:next tuesday", "SUMMARY:Night shift"]

    test "is named on the calendar's card, and the rest of the feed blocks",
         %{date: date} = ctx do
      assert :ok = sync_feed(ctx, document([@unreadable, event(date, "rota")]))

      assert card_notice(ctx) =~ "such as “Night shift”"
      refute "2:00 PM" in offered(ctx, date)
      assert {:error, :slot_taken} = book(ctx, date, "14:00")
    end

    test "is counted by the connection test", ctx do
      stub_feed(document([@unreadable, event(ctx.date, "rota")]))

      assert {:ok, message} =
               Provider.perform_connection_test(%{
                 subscription_url: "https://feeds.example.com/rota.ics"
               })

      assert message ==
               "Calendar feed reached: 1 event found. 1 event could not be read and does not block time."
    end

    test "keeps blocking the time it had when it could be read", %{date: date} = ctx do
      daily = event(date, "broken", ["RRULE:FREQ=DAILY"])
      assert :ok = sync_feed(ctx, document([daily, event(date, "gone")]))

      other = event(Date.add(date, 1), "rota")
      assert :ok = sync_feed(ctx, document([@unreadable, other]))

      assert card_notice(ctx) =~ "“Night shift”"
      refute "2:00 PM" in offered(ctx, date)
      assert {:error, :slot_taken} = book(ctx, date, "14:00")
      refute Repo.get_by(ProviderCalendarEventSchema, summary: "gone")

      # Deleted from the calendar, it goes like any other event.
      assert :ok = sync_feed(ctx, document([other]))
      assert "2:00 PM" in offered(ctx, date)
    end

    test "keeps blocking a series' other dates when only a changed date can be read",
         %{date: date} = ctx do
      daily = event(date, "broken", ["RRULE:FREQ=DAILY"])
      assert :ok = sync_feed(ctx, document([daily]))

      changed_date = [
        "UID:broken",
        "RECURRENCE-ID:#{stamp(date, ~T[14:00:00])}",
        "DTSTART:#{stamp(date, ~T[16:00:00])}",
        "DTEND:#{stamp(date, ~T[17:00:00])}",
        "SUMMARY:Later"
      ]

      assert :ok = sync_feed(ctx, document([@unreadable, changed_date]))

      assert card_notice(ctx) =~ "“Night shift”"
      refute "4:00 PM" in offered(ctx, date)
      assert "2:00 PM" in offered(ctx, date)

      next_day = Date.add(date, 1)
      refute "2:00 PM" in offered(ctx, next_day)
      assert {:error, :slot_taken} = book(ctx, next_day, "14:00")
    end

    test "does not keep a series alive that could be read but for one date", ctx do
      daily = event(ctx.date, "broken", ["RRULE:FREQ=DAILY"])
      assert :ok = sync_feed(ctx, document([daily]))
      refute "2:00 PM" in offered(ctx, ctx.date)

      moved = Enum.map(daily, &String.replace(&1, ["T14", "T15"], fn "T1" <> h -> "T0" <> h end))
      changed_date = ["RECURRENCE-ID:#{stamp(ctx.date, ~T[04:00:00])}" | @unreadable]
      assert :ok = sync_feed(ctx, document([moved, changed_date]))

      assert "2:00 PM" in offered(ctx, ctx.date)
    end

    test "does not keep an event alive that others of its UID have taken the place of",
         %{date: date} = ctx do
      assert :ok = sync_feed(ctx, document([event(date, "broken")]))
      refute "2:00 PM" in offered(ctx, date)

      others = for days <- [1, 2], do: event(Date.add(date, days), "broken")
      assert :ok = sync_feed(ctx, document([@unreadable | others]))

      assert card_notice(ctx) =~ "“Night shift”"
      assert "2:00 PM" in offered(ctx, date)
      refute "2:00 PM" in offered(ctx, Date.add(date, 1))
    end

    test "stays on the card while the feed is unchanged, and goes once it is read", ctx do
      document = document([@unreadable, event(ctx.date, "rota")])

      for _cycle <- 1..2 do
        assert :ok = sync_feed(ctx, document)
        assert card_notice(ctx) =~ "“Night shift”"
      end

      assert :ok = sync_feed(ctx, document([event(ctx.date, "broken"), event(ctx.date, "rota")]))
      assert card_notice(ctx) == nil
      assert Repo.reload!(ctx.integration).sync_error == nil
    end
  end

  describe "events without a UID" do
    defp without_uid(["UID:" <> _uid | lines]), do: lines

    test "block their times", %{date: date} = ctx do
      lunch = [
        "DTSTART:#{stamp(date, ~T[12:00:00])}",
        "DTEND:#{stamp(date, ~T[13:00:00])}",
        "SUMMARY:Lunch"
      ]

      document = document([without_uid(event(date, "Rota")), lunch])
      assert :ok = sync_feed(ctx, document)

      assert card_notice(ctx) == nil

      slots = offered(ctx, date)
      refute "2:00 PM" in slots
      refute "12:00 PM" in slots
      assert "4:00 PM" in slots
      assert {:error, :slot_taken} = book(ctx, date, "14:00")
      assert {:error, :slot_taken} = book(ctx, date, "12:00")
    end

    test "keep the UID made for them, and stand on their own", %{date: date} = ctx do
      # Written for one date of a series, but not of which.
      moved = event(date, "Rota", ["RECURRENCE-ID:#{stamp(Date.add(date, 1), ~T[14:00:00])}"])
      twice = [without_uid(moved), without_uid(moved)]

      uids =
        for other <- ["Lunch", "Dinner"] do
          sync_feed(ctx, document([event(Date.add(date, 1), other) | twice]))
          assert [%{uid: uid}] = Repo.all(where(ProviderCalendarEventSchema, summary: "Rota"))
          uid
        end

      assert [uid, uid] = uids
      refute "2:00 PM" in offered(ctx, date)
    end
  end

  describe "different events under one UID" do
    defp rows_by_start do
      ProviderCalendarEventSchema |> Repo.all() |> Map.new(&{&1.start_at, &1.uid})
    end

    test "each block their time, whichever comes last", %{date: date} = ctx do
      next = Date.add(date, 1)
      cancelled = event(Date.add(date, 2), "shift", ["STATUS:CANCELLED"])
      shifts = [event(date, "shift"), event(next, "shift"), cancelled]

      assert :ok = sync_feed(ctx, document(shifts))

      for day <- [date, next] do
        refute "2:00 PM" in offered(ctx, day)
        assert {:error, :slot_taken} = book(ctx, day, "14:00")
      end

      assert "2:00 PM" in offered(ctx, Date.add(date, 2))
    end

    test "keep the UIDs made for them when the feed is reordered or one is renamed",
         %{date: date} = ctx do
      next = Date.add(date, 1)
      assert :ok = sync_feed(ctx, document([event(date, "shift"), event(next, "shift")]))
      uids = rows_by_start()
      assert map_size(uids) == 2

      renamed =
        Enum.map(event(next, "shift"), &String.replace(&1, "SUMMARY:shift", "SUMMARY:On call"))

      assert :ok = sync_feed(ctx, document([renamed, event(date, "shift")]))

      assert Repo.get_by(ProviderCalendarEventSchema, summary: "On call")
      assert rows_by_start() == uids
    end

    test "are one event when they start at the same time", %{date: date} = ctx do
      assert :ok = sync_feed(ctx, document([event(date, "shift"), event(date, "shift")]))

      assert [%{uid: "shift"}] = Repo.all(ProviderCalendarEventSchema)
    end

    test "block the time of the copy that takes most of it, whichever comes last",
         %{date: date} = ctx do
      short = event(date, "shift")
      long = List.replace_at(short, 2, "DTEND:#{stamp(date, ~T[17:00:00])}")
      cancelled = List.replace_at(long, 2, "DTEND:#{stamp(date, ~T[18:00:00])}")
      cancelled = cancelled ++ ["STATUS:CANCELLED"]
      elsewhere = event(Date.add(date, 1), "shift")

      for copies <- [[long, short, cancelled], [cancelled, short, long]],
          others <- [[], [elsewhere]] do
        assert :ok = sync_feed(ctx, document(copies ++ others))

        slots = offered(ctx, date)
        refute "2:00 PM" in slots
        refute "4:00 PM" in slots
        assert "12:00 PM" in slots
        assert {:error, :slot_taken} = book(ctx, date, "16:00")
      end
    end

    test "run as long as the longest copy, where another ends on a date alone",
         %{date: date} = ctx do
      next = Date.add(date, 1)

      for {ends, ends_on} <- [
            {DateTime.new!(date, ~T[17:00:00]), date},
            {DateTime.new!(next, ~T[10:00:00]), next}
          ] do
        timed =
          List.replace_at(
            event(date, "shift"),
            2,
            "DTEND:#{stamp(DateTime.to_date(ends), DateTime.to_time(ends))}"
          )

        dated =
          List.replace_at(
            event(date, "shift"),
            2,
            "DTEND;VALUE=DATE:#{Date.to_iso8601(ends_on, :basic)}"
          )

        for copies <- [[timed, dated], [dated, timed]] do
          assert :ok = sync_feed(ctx, document(copies))

          assert [%{end_at: end_at}] = Repo.all(ProviderCalendarEventSchema)
          assert DateTime.compare(end_at, ends) == :eq
          assert {:error, :slot_taken} = book(ctx, date, "16:00")
        end
      end
    end

    test "keep blocking their times once none of them can be read", %{date: date} = ctx do
      next = Date.add(date, 1)
      rota = event(Date.add(date, 2), "rota")
      shifts = [event(date, "broken"), event(next, "broken")]
      assert :ok = sync_feed(ctx, document([rota | shifts]))

      # Twice, as the rows kept by one read are there for the next.
      for summary <- ["Night shift", "Late shift"] do
        unreadable = ["UID:broken", "DTSTART:next tuesday", "SUMMARY:#{summary}"]
        assert :ok = sync_feed(ctx, document([rota, unreadable, unreadable]))

        for day <- [date, next] do
          refute "2:00 PM" in offered(ctx, day)
          assert {:error, :slot_taken} = book(ctx, day, "14:00")
        end
      end

      # Deleted from the calendar, they go like any other event.
      assert :ok = sync_feed(ctx, document([rota]))
      for day <- [date, next], do: assert("2:00 PM" in offered(ctx, day))
    end

    test "keep what the host chose for one as others come to share its UID and go",
         %{date: date} = ctx do
      %{user: user, integration: integration} = ctx
      next = Date.add(date, 7)

      day = fn date ->
        [
          "UID:open",
          "DTSTART;VALUE=DATE:#{Date.to_iso8601(date, :basic)}",
          "SUMMARY:Open",
          "TRANSP:TRANSPARENT"
        ]
      end

      assert :ok = sync_feed(ctx, document([day.(date), event(date, "shift")]))
      :ok = Bookability.set(user.id, integration.id, "open", true)

      {:ok, _override} =
        ColourOverrides.set_event_colour(user.id, {:external, integration.id, "shift"}, "sage")

      chosen = Repo.all(ProviderCalendarEventSchema)
      alone = [day.(date), event(date, "shift")]
      shared = [day.(next), event(next, "shift") | alone]

      for feed <- [shared, Enum.reverse(shared), alone] do
        assert :ok = sync_feed(ctx, document(feed))
        assert offered(ctx, date) == []
        assert "12:00 PM" in offered(ctx, next)

        # The same rows, under whatever UID they now have.
        [open, shift] =
          for row <- Enum.sort_by(chosen, &(&1.summary != "Open")), do: Repo.reload!(row)

        assert Bookability.for_user(user.id) == %{{integration.id, open.uid} => true}

        assert ColourOverrides.overrides_for(user.id) ==
                 %{{:external, integration.id, shift.uid} => "sage"}
      end

      assert ProviderCalendarEventSchema |> Repo.all() |> Enum.map(& &1.uid) |> Enum.sort() ==
               ["open", "shift"]
    end

    test "leave a series, its changed dates and an event of its UID as they are",
         %{date: date} = ctx do
      changed_date = [
        "UID:shift",
        "RECURRENCE-ID:#{stamp(Date.add(date, 1), ~T[14:00:00])}",
        "DTSTART:#{stamp(Date.add(date, 1), ~T[16:00:00])}",
        "DTEND:#{stamp(Date.add(date, 1), ~T[17:00:00])}",
        "SUMMARY:Later"
      ]

      daily = event(date, "shift", ["RRULE:FREQ=DAILY;COUNT=2"])
      extra = event(Date.add(date, 5), "shift")
      assert :ok = sync_feed(ctx, document([changed_date, daily, extra]))

      day = &Date.to_iso8601(&1, :basic)

      assert ProviderCalendarEventSchema |> Repo.all() |> Enum.map(& &1.uid) |> Enum.sort() ==
               [
                 "shift",
                 "shift_#{day.(date)}T140000",
                 "shift_#{day.(Date.add(date, 1))}T140000"
               ]

      next = Date.add(date, 1)
      assert "2:00 PM" in offered(ctx, next)
      refute "4:00 PM" in offered(ctx, next)
    end
  end

  describe "an event that lists the dates it repeats on" do
    test "blocks each of them, and none it excludes", %{date: date} = ctx do
      next = Date.add(date, 7)

      shifts =
        event(Date.add(date, -7), "Shift", [
          "RDATE:#{stamp(date, ~T[14:00:00])},#{stamp(next, ~T[12:00:00])}",
          "RDATE:#{stamp(next, ~T[15:00:00])}",
          "EXDATE:#{stamp(next, ~T[15:00:00])}"
        ])

      assert :ok = sync_feed(ctx, document([shifts]))

      assert card_notice(ctx) == nil
      refute "2:00 PM" in offered(ctx, date)
      assert "12:00 PM" in offered(ctx, date)
      refute "12:00 PM" in offered(ctx, next)
      assert "3:00 PM" in offered(ctx, next)

      assert {:error, :slot_taken} = book(ctx, date, "14:00")
      assert {:error, :slot_taken} = book(ctx, next, "12:00")
      assert {:ok, _meeting} = book(ctx, next, "15:00")
    end

    test "keeps on every date what the host chose for the event", %{date: date} = ctx do
      %{user: user, integration: integration} = ctx
      next = Date.add(date, 7)
      later = Date.add(date, 1500)

      day = fn uid, transparency, listed ->
        dates = Enum.map_join(listed, ",", &Date.to_iso8601(&1, :basic))

        [
          "UID:#{uid}",
          "DTSTART;VALUE=DATE:#{Date.to_iso8601(date, :basic)}",
          "SUMMARY:#{uid}",
          "TRANSP:#{transparency}"
        ] ++ if(listed == [], do: [], else: ["RDATE;VALUE=DATE:#{dates}"])
      end

      assert :ok = sync_feed(ctx, document([day.("open", "TRANSPARENT", [])]))
      assert "2:00 PM" in offered(ctx, date)

      :ok = Bookability.set(user.id, integration.id, "open", true)

      {:ok, _override} =
        ColourOverrides.set_event_colour(user.id, {:external, integration.id, "open"}, "sage")

      assert offered(ctx, date) == []

      listed = document([day.("open", "TRANSPARENT", [next, later])])
      assert :ok = sync_feed(ctx, listed)

      for blocked <- [date, next] do
        assert offered(ctx, blocked) == []
        assert {:error, :slot_taken} = book(ctx, blocked, "14:00")
      end

      uids = Enum.map([date, next, later], &"open_#{Date.to_iso8601(&1, :basic)}")
      assert Bookability.for_user(user.id) == Map.new(uids, &{{integration.id, &1}, true})

      assert ColourOverrides.overrides_for(user.id) ==
               Map.new(uids, &{{:external, integration.id, &1}, "sage"})

      # From here on a date has its own choice, which the next refresh keeps.
      :ok = Bookability.clear(user.id, integration.id, Enum.at(uids, 1))

      assert :ok =
               sync_feed(
                 ctx,
                 document([
                   day.("other", "OPAQUE", []) | [day.("open", "TRANSPARENT", [next, later])]
                 ])
               )

      assert "2:00 PM" in offered(ctx, next)
    end

    test "blocks, all day, the day a date is written with", %{date: date} = ctx do
      day = fn days -> date |> Date.add(days) |> Date.to_iso8601(:basic) end

      leave = [
        "UID:leave",
        "SUMMARY:Leave",
        "DTSTART;VALUE=DATE:#{day.(-7)}",
        "RDATE;TZID=Europe/Berlin:#{day.(0)}T000000,#{day.(7)}T000000",
        "EXDATE;TZID=Europe/Berlin:#{day.(7)}T000000"
      ]

      assert :ok = sync_feed(ctx, document([leave]))

      assert offered(ctx, date) == []
      assert {:error, :slot_taken} = book(ctx, date, "14:00")
      assert "2:00 PM" in offered(ctx, Date.add(date, 7))
    end

    test "is named on the card for a period of another length than its own",
         %{date: date} = ctx do
      period = fn length ->
        ["RDATE;VALUE=PERIOD:#{stamp(Date.add(date, 1), ~T[14:00:00])}/#{length}"]
      end

      assert :ok = sync_feed(ctx, document([event(date, "Shift", period.("PT1H"))]))
      assert card_notice(ctx) == nil
      refute "2:00 PM" in offered(ctx, Date.add(date, 1))

      assert :ok = sync_feed(ctx, document([event(date, "Shift", period.("PT3H"))]))
      assert card_notice(ctx) =~ "such as “Shift”"
    end

    test "is named on the card when one of them cannot be read", %{date: date} = ctx do
      shifts = event(date, "Shift", ["RDATE:#{stamp(Date.add(date, 1), ~T[14:00:00])},soon"])
      assert :ok = sync_feed(ctx, document([shifts]))

      assert card_notice(ctx) =~ "such as “Shift”"
      refute "2:00 PM" in offered(ctx, date)
      refute "2:00 PM" in offered(ctx, Date.add(date, 1))
    end
  end

  describe "a change of one date of a series and all later ones" do
    defp moved_from(start, slot, rule) do
      change = [
        "UID:Rota",
        "RECURRENCE-ID;RANGE=THISANDFUTURE:#{stamp(slot, ~T[14:00:00])}",
        "DTSTART:#{stamp(slot, ~T[12:00:00])}",
        "DTEND:#{stamp(slot, ~T[13:00:00])}",
        "SUMMARY:Rota, earlier"
      ]

      [event(start, "Rota", ["RRULE:" <> rule]), change]
    end

    test "is made on that date and named on the card", %{date: date} = ctx do
      assert :ok = sync_feed(ctx, document(moved_from(Date.add(date, -7), date, "FREQ=DAILY")))

      assert card_notice(ctx) =~ "such as “Rota, earlier”"
      refute "12:00 PM" in offered(ctx, date)
      assert {:error, :slot_taken} = book(ctx, date, "12:00")
      # Later dates keep the time they had.
      refute "2:00 PM" in offered(ctx, Date.add(date, 1))
    end

    test "is not named once the series is over", %{date: date} = ctx do
      start = Date.add(date, -400)
      ended = moved_from(start, Date.add(start, 2), "FREQ=DAILY;COUNT=5")

      assert :ok = sync_feed(ctx, document([event(date, "today") | ended]))
      assert card_notice(ctx) == nil
    end
  end

  describe "a series repeating by a rule that is not followed" do
    test "blocks its first date and is named on the card", %{date: date} = ctx do
      hourly = event(date, "Medication", ["RRULE:FREQ=HOURLY;INTERVAL=4"])
      assert :ok = sync_feed(ctx, document([hourly]))

      assert card_notice(ctx) =~ "such as “Medication”"
      refute "2:00 PM" in offered(ctx, date)
      assert {:error, :slot_taken} = book(ctx, date, "14:00")
    end

    test "is not named for spelling out the time it starts at", %{date: date} = ctx do
      daily = event(date, "Stand-up", ["RRULE:FREQ=DAILY;BYHOUR=14;BYMINUTE=0"])
      assert :ok = sync_feed(ctx, document([daily]))

      assert card_notice(ctx) == nil
      refute "2:00 PM" in offered(ctx, date)
    end
  end
end
