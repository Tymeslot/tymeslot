defmodule Tymeslot.Availability.OfferSlowCalendarTest do
  @moduledoc """
  A host's calendar server that takes longer than a visitor is kept waiting:
  the visitor is told, and the read they started serves whoever asks next.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability
  @moduletag :calendar

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Availability.Offer
  alias Tymeslot.CalendarMock
  alias Tymeslot.TestMocks

  @timezone "Etc/UTC"

  setup do
    TestMocks.setup_all_mocks()
    %{user: user, profile: profile} = create_bookable_profile(timezone: @timezone)
    meeting_type = insert(:meeting_type, user: user, duration_minutes: 60, is_active: true)

    %{
      request: %{profile: profile, user_timezone: @timezone, meeting_type: meeting_type},
      date: Date.to_iso8601(next_bookable_weekday())
    }
  end

  # The server answers when the test lets it.
  defp stub_waiting_calendar do
    test = self()

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start_date, _end_date ->
      send(test, {:reading, self()})

      receive do
        :answer -> {:ok, []}
      end
    end)
  end

  defp wait(milliseconds),
    do: with_scoped_config(:tymeslot, :visitor_calendar_wait_ms, milliseconds)

  defp finish(reader) do
    ref = Process.monitor(reader)
    send(reader, :answer)
    assert_receive {:DOWN, ^ref, :process, ^reader, _reason}, 5_000
  end

  test "the visitor is let go, and the read goes on for whoever asks next", context do
    %{request: request, date: date} = context
    stub_waiting_calendar()

    wait(50)
    assert {:error, :calendar_slow} = Offer.slots_for_date(request, date, 60)
    assert_receive {:reading, reader}

    # A second visitor waits for the read under way rather than starting one.
    assert {:error, :calendar_slow} = Offer.slots_for_date(request, date, 60)

    finish(reader)
    wait(30_000)

    assert {:ok, [_first | _rest]} = Offer.slots_for_date(request, date, 60)
    refute_received {:reading, _another}
  end

  test "the organiser's own view waits for as long as the read takes", context do
    %{request: request, date: date} = context
    test = self()

    # Read by the asking process itself, so no wait can end it.
    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start_date, _end_date ->
      send(test, {:read_by, self()})
      {:ok, []}
    end)

    wait(0)

    assert {:ok, [_first | _rest]} =
             Offer.slots_for_date(Map.put(request, :organiser_view, true), date, 60)

    assert_received {:read_by, ^test}
  end
end
