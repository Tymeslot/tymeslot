defmodule Tymeslot.Integrations.Calendar.ChangedDateFormsTest do
  @moduledoc """
  A date of a series that was moved or cancelled on its own, in a calendar file
  whose `RECURRENCE-ID` names it in another form than the series is written in:
  on the clock of another time zone. The time it had is free on the booking page
  and on submit, and what the host chose for the date stays on it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.BusyTimeHelpers

  alias Tymeslot.Integrations.Calendar.ColourOverrideQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema

  @uid "standup@example.com"
  @berlin "Europe/Berlin"
  @new_york "America/New_York"

  @calendars [
    {"in a subscribed feed", :setup_feed_host, :sync},
    {"in a calendar on a CalDAV server", :setup_caldav_host, :serve}
  ]

  for {where, setup, read} <- @calendars do
    describe "a date named in another zone, #{where}" do
      setup setup

      @read read

      test "frees its first hour once it is moved", %{date: date} = ctx do
        show(@read, ctx, document([weekly(date), moved(date)]))

        slots = offered(ctx, date)
        assert "2:00 PM" in slots
        refute "4:00 PM" in slots
        assert {:error, :slot_taken} = book(ctx, date, "16:00")
        assert {:ok, _meeting} = book(ctx, date, "14:00")

        # The dates that were not changed keep theirs.
        next = Date.add(date, 7)
        refute berlin_hour(date, next) in offered(ctx, next)
      end

      test "is free once it is cancelled", %{date: date} = ctx do
        show(@read, ctx, document([weekly(date), moved(date) ++ ["STATUS:CANCELLED"]]))

        slots = offered(ctx, date)
        assert "2:00 PM" in slots
        assert "4:00 PM" in slots
        assert {:ok, _meeting} = book(ctx, date, "14:00")
      end
    end
  end

  describe "a changed date cached beside its original one" do
    setup :setup_feed_host

    test "takes its place, with the colour the host gave it", %{date: date} = ctx do
      # Without its zone the date is filed under the hour as written.
      cached = String.replace(document([weekly(date), moved(date)]), "ID;TZID=#{@new_york}", "ID")
      assert :ok = sync_feed(ctx, cached)
      assert [_original, _changed] = rows = rows_on(ctx, date)
      changed = Enum.find(rows, & &1.provider_metadata["recurrence_id"])
      colour(ctx, changed.uid, "sage")

      assert :ok = sync_feed(ctx, document([weekly(date), moved(date)]))

      assert [row] = rows_on(ctx, date)
      assert row.id == changed.id
      assert row.uid == "#{@uid}_#{wall(at(date, ~T[14:00:00]), @berlin)}"

      assert ColourOverrideQueries.external_colour(ctx.user.id, ctx.integration.id, row.uid) ==
               "sage"
    end
  end

  defp show(:sync, ctx, document), do: assert(:ok = sync_feed(ctx, document))
  defp show(:serve, _ctx, document), do: serve_calendar([document])

  # Weekly in Berlin, at 14:00 UTC on `date`.
  defp weekly(date) do
    [
      "UID:#{@uid}",
      "DTSTART;TZID=#{@berlin}:#{wall(at(date, ~T[14:00:00]), @berlin)}",
      "DURATION:PT30M",
      "RRULE:FREQ=WEEKLY",
      "SUMMARY:Stand-up"
    ]
  end

  # The one of `date`, two hours later.
  defp moved(date) do
    [
      "UID:#{@uid}",
      "RECURRENCE-ID;TZID=#{@new_york}:#{wall(at(date, ~T[14:00:00]), @new_york)}",
      "DTSTART;TZID=#{@new_york}:#{wall(at(date, ~T[16:00:00]), @new_york)}",
      "DURATION:PT30M",
      "SUMMARY:Stand-up"
    ]
  end

  # The hour in UTC of the date `next` of the series.
  defp berlin_hour(date, next) do
    time = date |> at(~T[14:00:00]) |> DateTime.shift_zone!(@berlin) |> DateTime.to_time()

    next
    |> DateTime.new!(time, @berlin)
    |> DateTime.shift_zone!("Etc/UTC")
    |> Calendar.strftime("%-I:%M %p")
  end

  defp at(date, time), do: DateTime.new!(date, time)

  defp wall(instant, zone),
    do: instant |> DateTime.shift_zone!(zone) |> Calendar.strftime("%Y%m%dT%H%M%S")

  defp colour(ctx, uid, colour) do
    assert {:ok, _set} =
             ColourOverrideQueries.set_external(ctx.user.id, ctx.integration.id, uid, colour)
  end

  defp rows_on(%{integration: integration}, date) do
    ProviderCalendarEventSchema
    |> where([e], e.calendar_integration_id == ^integration.id)
    |> Repo.all()
    |> Enum.filter(&(DateTime.to_date(&1.start_at) == date))
  end
end
