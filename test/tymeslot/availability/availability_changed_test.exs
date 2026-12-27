defmodule Tymeslot.Availability.AvailabilityChangedTest do
  @moduledoc """
  A host's settings change while their booking page is cached.

  The month view's days are cached per host, and neither the host's timezone
  nor their booking limits are part of the key. A change to either reaches
  the next page view at once, rather than after the cache's lifetime. So does
  a change made while the host's calendars are being read, and a meeting type
  that can be booked further ahead than the events cached so far.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability
  @moduletag :profiles

  import Mox
  import Tymeslot.AvailabilityTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Availability
  alias Tymeslot.Availability.Offer
  alias Tymeslot.CalendarMock
  alias Tymeslot.Integrations.Calendar.Runtime.RequestCoalescer
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  @booker_timezone "Etc/UTC"

  setup do
    TestMocks.setup_all_mocks()

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)

    # Open 11:00 to 17:00, Monday to Friday, on the host's clock.
    %{user: user, profile: profile, schedule: schedule} =
      create_bookable_profile(timezone: "Etc/UTC")

    monday = monday_after(next_bookable_weekday())

    %{user: user, profile: profile, schedule: schedule, monday: monday}
  end

  test "a host's new timezone reaches the booking page's month view at once", context do
    %{profile: profile, monday: monday} = context
    sunday = Date.add(monday, -1)

    assert days(profile, sunday, monday) == %{
             Date.to_iso8601(sunday) => false,
             Date.to_iso8601(monday) => true
           }

    # Monday 11:00 in Kiritimati (UTC+14) is Sunday 21:00 for this booker.
    {:ok, moved} = Profiles.update_timezone(profile, "Pacific/Kiritimati")

    assert days(moved, sunday, monday)[Date.to_iso8601(sunday)] == true
  end

  test "a new daily booking cap closes a day that already has a booking", context do
    %{user: user, profile: profile, monday: monday} = context
    booked_at = DateTime.new!(monday, ~T[12:00:00], "Etc/UTC")

    insert(:meeting,
      organizer_user_id: user.id,
      start_time: booked_at,
      end_time: DateTime.add(booked_at, 30, :minute)
    )

    assert days(profile, monday, monday) == %{Date.to_iso8601(monday) => true}

    {:ok, capped} = Profiles.update_booking_limit(profile, :max_bookings_per_day, 1)

    assert days(capped, monday, monday) == %{Date.to_iso8601(monday) => false}
  end

  test "a page view after a change does not share a calendar read started before it", context do
    %{user: user, profile: profile, monday: monday} = context
    monday_key = Date.to_iso8601(monday)
    hold_calendar_reads()

    before = Task.async(fn -> days(profile, monday, monday) end)
    assert_receive {:reading, old_read}

    :ok = Availability.changed(user.id)

    later = Task.async(fn -> days(profile, monday, monday) end)
    assert_receive {:reading, new_read}
    send(new_read, {:answer, [busy_day(monday)]})
    assert Task.await(later) == %{monday_key => false}

    # The older read, answering last, reaches the view that waited for it and
    # does not replace the newer answer.
    send(old_read, {:answer, []})
    assert Task.await(before) == %{monday_key => true}
    assert days(profile, monday, monday) == %{monday_key => false}
  end

  describe "a meeting type booked further ahead than the cached events reach" do
    setup %{schedule: schedule, monday: monday} do
      schedule |> Changeset.change(advance_booking_days: 30) |> Repo.update!()
      busy_monday = Date.add(monday, 70)

      # A provider answers with the events of the range it was asked for.
      stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, to ->
        {:ok, if(Date.before?(busy_monday, to), do: [busy_day(busy_monday)], else: [])}
      end)

      %{busy_monday: busy_monday}
    end

    test "shows the host's busy days once it is created", context do
      %{user: user, profile: profile, monday: monday, busy_monday: busy_monday} = context
      assert days(profile, monday, monday) == %{Date.to_iso8601(monday) => true}

      {:ok, type} =
        MeetingTypes.create_meeting_type(%{
          user_id: user.id,
          name: "Next season",
          duration_minutes: 30,
          advance_booking_days: 180
        })

      assert days(profile, busy_monday, Date.add(busy_monday, 1), type) == %{
               Date.to_iso8601(busy_monday) => false,
               Date.to_iso8601(Date.add(busy_monday, 1)) => true
             }
    end

    test "shows the host's busy days once it is switched on", context do
      %{user: user, profile: profile, monday: monday, busy_monday: busy_monday} = context
      type = insert(:meeting_type, user: user, advance_booking_days: 180, is_active: false)
      assert days(profile, monday, monday) == %{Date.to_iso8601(monday) => true}

      {:ok, type} = MeetingTypes.toggle_meeting_type_status(type, %{is_active: true})

      assert days(profile, busy_monday, Date.add(busy_monday, 1), type) == %{
               Date.to_iso8601(busy_monday) => false,
               Date.to_iso8601(Date.add(busy_monday, 1)) => true
             }
    end
  end

  # Calendar reads go through the coalescer, as they do outside tests, and each
  # one reports itself and then answers the events it is sent.
  defp hold_calendar_reads do
    test_pid = self()

    stub(CalendarMock, :get_events_for_range_fresh, fn user_id, from, to ->
      RequestCoalescer.coalesce(user_id, from, to, fn ->
        send(test_pid, {:reading, self()})

        receive do
          {:answer, events} -> {:ok, events}
        after
          5_000 -> {:error, :test_timeout}
        end
      end)
    end)
  end

  defp busy_day(date) do
    TestMocks.mock_calendar_event(
      start_time: DateTime.new!(date, ~T[00:00:00], "Etc/UTC"),
      end_time: DateTime.new!(date, ~T[23:59:00], "Etc/UTC")
    )
  end

  # The month view as a fresh page view requests it, with the profile as the
  # page loads it.
  defp days(profile, first, last, meeting_type \\ nil) do
    request = %{profile: profile, user_timezone: @booker_timezone, meeting_type: meeting_type}
    {:ok, days} = Offer.days_in_range(request, first, last, 30)
    days
  end

  defp monday_after(date), do: Date.add(date, 8 - Date.day_of_week(date))
end
