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

  import Tymeslot.BusyTimeHelpers

  setup :setup_feed_host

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
end
