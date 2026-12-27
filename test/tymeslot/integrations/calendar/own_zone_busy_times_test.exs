defmodule Tymeslot.Integrations.Calendar.OwnZoneBusyTimesTest do
  @moduledoc """
  What a series in a time zone only its calendar knows takes from the booking
  page, on the page and on submit, once the clocks there have changed since its
  first date.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.BusyTimeHelpers

  alias Tymeslot.Integrations.Calendar.ColourOverrideQueries
  alias Tymeslot.Integrations.Calendar.ICalNormaliser
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.IntegrationCacheQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Test.ICalSeriesFixtures
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.ConnectionLabels

  @berlin "Europe/Berlin"
  @tzid "TZID=Customized Time Zone"

  describe "in a subscribed feed" do
    setup :setup_feed_host

    test "it blocks its own hour", %{date: date} = ctx do
      assert :ok = sync_feed(ctx, calendar([weekly(date)]))
      assert_blocks_two_o_clock_alone(ctx)
    end

    test "a date it excludes is free", %{date: date} = ctx do
      excluded = "EXDATE;#{@tzid}:#{on_wall(date)}"
      assert :ok = sync_feed(ctx, calendar([weekly(date, [excluded])]))

      assert "2:00 PM" in offered(ctx, date)
      assert {:ok, _meeting} = book(ctx, date, "14:00")
    end

    test "a date moved to another hour frees its first one", %{date: date} = ctx do
      assert :ok = sync_feed(ctx, calendar([weekly(date), moved(date)]))
      assert_blocks_four_o_clock_alone(ctx)
    end

    test "a moved date cached by a count in UTC keeps its row and its colour", ctx do
      %{date: date, integration: integration, user: user} = ctx
      document = calendar([weekly(date), moved(date)])
      cache_as_counted_in_utc(integration, document)

      # Its original date blocked an hour beside it, and is replaced by it.
      assert [_original, _moved] = rows = rows_on(integration, date)
      moved = Enum.find(rows, & &1.provider_metadata["recurrence_id"])

      {:ok, _set} =
        ColourOverrideQueries.set_external(user.id, integration.id, moved.uid, "sage")

      assert :ok = sync_feed(ctx, document)

      assert [row] = rows_on(integration, date)
      assert row.id == moved.id
      refute row.uid == moved.uid
      assert ColourOverrideQueries.external_colour(user.id, integration.id, row.uid) == "sage"
      assert_blocks_four_o_clock_alone(ctx)
    end

    test "the host is told of a zone that cannot be read, once it is", %{date: date} = ctx do
      unreadable =
        [weekly(date)] |> calendar() |> String.replace("BYMONTH=10;BYDAY=-1SU", "BYWEEKNO=43")

      assert :ok = sync_feed(ctx, unreadable)
      assert card_notice(ctx) =~ "such as “Stand-up”"

      assert :ok = sync_feed(ctx, calendar([weekly(date)]))
      refute card_notice(ctx)
    end
  end

  describe "in a calendar on a CalDAV server" do
    setup :setup_caldav_host

    test "it blocks its own hour", %{date: date} = ctx do
      serve_calendar([calendar([weekly(date)])])
      assert_blocks_two_o_clock_alone(ctx)
    end

    test "a date moved to another hour frees its first one", %{date: date} = ctx do
      serve_calendar([calendar([weekly(date), moved(date)])])
      assert_blocks_four_o_clock_alone(ctx)
    end
  end

  # An hour either side is what the series would block by its first offset.
  defp assert_blocks_two_o_clock_alone(%{date: date} = ctx) do
    slots = offered(ctx, date)
    refute "2:00 PM" in slots
    refute "2:30 PM" in slots
    assert "12:00 PM" in slots
    assert "4:00 PM" in slots

    assert {:error, :slot_taken} = book(ctx, date, "14:15")
    assert {:ok, _meeting} = book(ctx, date, "12:00")
  end

  defp assert_blocks_four_o_clock_alone(%{date: date} = ctx) do
    slots = offered(ctx, date)
    assert "2:00 PM" in slots
    refute "4:00 PM" in slots

    assert {:error, :slot_taken} = book(ctx, date, "16:00")
    assert {:ok, _meeting} = book(ctx, date, "14:00")
  end

  defp rows_on(integration, date) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^integration.id)
    |> Repo.all()
    |> Enum.filter(&(DateTime.to_date(&1.start_at) == date))
  end

  # The rows of the feed as they were cached while the zone's definition was not
  # carried past the event's own times.
  defp cache_as_counted_in_utc(integration, document) do
    {:ok, raws} = ICalParser.parse(document)

    context = %{
      calendar_integration_id: integration.id,
      provider_calendar_id: "subscription",
      synced_at: DateTime.utc_now()
    }

    {:ok, events} =
      raws
      |> Enum.map(&Map.merge(&1, %{vtimezone: nil, recurrence_id_at: nil}))
      |> ICalNormaliser.normalise_events(context, :ics_url)

    rows = Enum.map(events, &ProviderCalendarEventSchema.from_calendar_event/1)
    assert {:ok, _count} = IntegrationCacheQueries.replace_cached_rows(integration.id, :all, rows)
  end

  defp card_notice(%{integration: integration}),
    do: ConnectionLabels.calendar_notice(Repo.reload!(integration), %{status: :healthy})

  defp calendar(events) do
    events
    |> document()
    |> String.replace("BEGIN:VEVENT", ICalSeriesFixtures.custom_vtimezone() <> "BEGIN:VEVENT",
      global: false
    )
  end

  # An hour a week, at 14:00 UTC on `date`, since before the clocks last changed.
  defp weekly(date, lines \\ []) do
    [
      "UID:standup@example.com",
      "DTSTART;#{@tzid}:#{date |> before_the_change() |> wall(time(date))}",
      "DURATION:PT1H",
      "RRULE:FREQ=WEEKLY",
      "SUMMARY:Stand-up"
    ] ++ lines
  end

  defp moved(date) do
    [
      "UID:standup@example.com",
      "RECURRENCE-ID;#{@tzid}:#{on_wall(date)}",
      "DTSTART;#{@tzid}:#{wall(date, Time.add(time(date), 2, :hour))}",
      "DURATION:PT1H",
      "SUMMARY:Stand-up"
    ]
  end

  defp before_the_change(date) do
    offset = &(&1 |> DateTime.new!(~T[12:00:00], @berlin) |> Map.fetch!(:std_offset))

    date
    |> Stream.iterate(&Date.add(&1, -7))
    |> Enum.find(&(offset.(&1) != offset.(date)))
  end

  defp on_wall(date), do: wall(date, time(date))
  defp wall(date, time), do: Calendar.strftime(NaiveDateTime.new!(date, time), "%Y%m%dT%H%M%S")

  defp time(date),
    do: date |> DateTime.new!(~T[14:00:00]) |> DateTime.shift_zone!(@berlin) |> DateTime.to_time()
end
