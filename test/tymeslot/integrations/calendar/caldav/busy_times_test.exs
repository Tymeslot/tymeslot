defmodule Tymeslot.Integrations.Calendar.CalDAV.BusyTimesTest do
  @moduledoc """
  What the events of a calendar on a CalDAV server take from the booking page,
  on the page and on submit.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.BusyTimeHelpers

  setup :setup_caldav_host

  test "an event that lists the dates it repeats on blocks each of them", %{date: date} = ctx do
    serve_calendar([
      document([
        [
          "UID:shift",
          "DTSTART:#{stamp(Date.add(date, -7), ~T[14:00:00])}",
          "DTEND:#{stamp(Date.add(date, -7), ~T[15:00:00])}",
          "RDATE:#{stamp(date, ~T[14:00:00])}",
          "SUMMARY:Shift"
        ]
      ])
    ])

    slots = offered(ctx, date)
    refute "2:00 PM" in slots
    assert "12:00 PM" in slots

    assert {:error, :slot_taken} = book(ctx, date, "14:00")
    assert {:ok, _meeting} = book(ctx, date, "12:00")
  end
end
