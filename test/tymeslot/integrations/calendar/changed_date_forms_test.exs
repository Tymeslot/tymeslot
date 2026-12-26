defmodule Tymeslot.Integrations.Calendar.ChangedDateFormsTest do
  @moduledoc """
  A date of a series that was moved or cancelled on its own, in a calendar file
  whose `RECURRENCE-ID` names it in another form than the series is written in:
  on the clock of another time zone, or a date of an all-day series with a time.
  The time it had is free on the booking page and on submit, and what the host
  chose for the date stays on it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.BusyTimeHelpers

  alias Ecto.Changeset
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

  # An all-day series named by a time as well, which RFC 5545 §3.8.4.4 rules
  # out and some programs write.
  @named_by [
    {"its date", "RECURRENCE-ID;VALUE=DATE:", ""},
    {"local midnight", "RECURRENCE-ID:", "T000000"},
    {"midnight in a zone", "RECURRENCE-ID;TZID=#{@berlin}:", "T000000"},
    {"midnight in UTC", "RECURRENCE-ID:", "T000000Z"}
  ]

  for {where, setup, read} <- @calendars, {form, name, time} <- @named_by do
    describe "a date of an all-day series named by #{form}, #{where}" do
      setup setup

      @read read
      @names {name, time}

      test "is free once it is moved", %{date: date} = ctx do
        moved_to = Date.add(date, 7)
        show(@read, ctx, document([days_off(date), day_off(date, moved_to, @names)]))

        assert "2:00 PM" in offered(ctx, date)
        assert offered(ctx, moved_to) == []
        assert {:error, :slot_taken} = book(ctx, moved_to, "14:00")
        assert {:ok, _meeting} = book(ctx, date, "14:00")

        # The dates that were not changed keep theirs.
        assert offered(ctx, Date.add(date, 14)) == []
      end

      test "is free once it is cancelled", %{date: date} = ctx do
        cancelled = day_off(date, date, @names) ++ ["STATUS:CANCELLED"]
        show(@read, ctx, document([days_off(date), cancelled]))

        assert "2:00 PM" in offered(ctx, date)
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

    test "of an all-day series takes its place too", %{date: date} = ctx do
      moved_to = Date.add(date, 7)
      named = {"RECURRENCE-ID:", "T000000Z"}
      feed = document([days_off(date), day_off(date, moved_to, named)])
      assert :ok = sync_feed(ctx, feed)

      # As it is cached where it is filed under the time as written.
      former_uid = "#{@uid}_#{day(date)}T000000"
      changed = Repo.get_by!(ProviderCalendarEventSchema, start_date: moved_to)
      changed |> Changeset.change(uid: former_uid) |> Repo.update!()
      colour(ctx, former_uid, "sage")

      # A feed that has not changed is not read again.
      assert :ok = sync_feed(ctx, feed <> "\r\n")

      now = Repo.reload!(changed)
      assert now.uid == "#{@uid}_#{day(date)}"
      refute Repo.get_by(ProviderCalendarEventSchema, uid: former_uid)

      assert ColourOverrideQueries.external_colour(ctx.user.id, ctx.integration.id, now.uid) ==
               "sage"
    end
  end

  # Every other week, all day.
  defp days_off(date) do
    [
      "UID:#{@uid}",
      "DTSTART;VALUE=DATE:#{day(date)}",
      "RRULE:FREQ=WEEKLY;INTERVAL=2",
      "SUMMARY:Day off"
    ]
  end

  # The one of `date`, on `moved_to`.
  defp day_off(date, moved_to, {name, time}) do
    [
      "UID:#{@uid}",
      name <> day(date) <> time,
      "DTSTART;VALUE=DATE:#{day(moved_to)}",
      "SUMMARY:Day off"
    ]
  end

  defp day(date), do: Date.to_iso8601(date, :basic)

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
