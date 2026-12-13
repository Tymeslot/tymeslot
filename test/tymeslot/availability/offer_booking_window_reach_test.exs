defmodule Tymeslot.Availability.OfferBookingWindowReachTest do
  @moduledoc """
  The calendar read behind the booking page covers the host's whole booking
  window. It starts two days before today in UTC, because a host behind UTC
  is still on an earlier date, and ends two days past the last bookable date,
  so a meeting starting on that date and running for up to a day is checked
  against the events it runs into. One cached read serves every schedule and
  meeting type of the host, so the window is the longest any of them opens.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Ecto.Changeset
  alias Tymeslot.Availability.Offer.HostCalendar
  alias Tymeslot.CalendarMock
  alias Tymeslot.Clock
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_all_mocks()
    freeze_clock_unless_frozen()

    test_pid = self()

    expect(CalendarMock, :get_events_for_range_fresh, fn _user_id, start_date, end_date ->
      send(test_pid, {:fetched, start_date, end_date})
      {:ok, []}
    end)

    %{today: Clock.utc_today()}
  end

  test "the read runs from two days before today to two days past the schedule's window",
       %{today: today} do
    host = create_bookable_profile()
    host.schedule |> Changeset.change(advance_booking_days: 45) |> Repo.update!()

    offered(host.profile, next_bookable_weekday(), 30)

    assert_received {:fetched, start_date, end_date}
    assert start_date == Date.add(today, -2)
    assert end_date == Date.add(today, 45 + 2)
  end

  test "a meeting type opening a longer window than the schedule stretches the read",
       %{today: today} do
    host = create_bookable_profile()
    insert(:meeting_type, user: host.user, advance_booking_days: 200)

    offered(host.profile, next_bookable_weekday(), 30)

    assert_received {:fetched, _start_date, end_date}
    assert end_date == Date.add(today, 200 + 2)
  end

  test "a host without a stored profile is read over the default 90 days", %{today: today} do
    user = insert(:user)

    assert {:ok, []} = HostCalendar.for_window(%{profile: %{user_id: user.id}}, {today, today})

    assert_received {:fetched, start_date, end_date}
    assert start_date == Date.add(today, -2)
    assert end_date == Date.add(today, 90 + 2)
  end
end
