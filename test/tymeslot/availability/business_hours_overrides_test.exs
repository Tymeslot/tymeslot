defmodule Tymeslot.Availability.BusinessHoursOverridesTest do
  @moduledoc """
  Tests that date-specific availability overrides take precedence over weekly schedule
  in business hours calculations.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability

  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Availability.BusinessHours
  alias Tymeslot.Availability.Calculate
  alias Tymeslot.Availability.WeeklySchedule

  # April 6, 2026 is a Monday (day_of_week 1)
  @monday ~D[2026-04-06]
  # April 4, 2026 is a Saturday (day_of_week 6)
  @saturday ~D[2026-04-04]

  setup do
    user = insert(:user)
    profile = insert(:profile, user: user)
    schedule = insert(:availability_schedule, profile: profile, is_default: true)

    %{schedule: schedule}
  end

  describe "the days the booking page draws as bookable" do
    # The week strip renders each day through this function
    # (`CalendarDays.business_hours_lookup/5`), so it is where an override
    # that opens a day without hours becomes a day a visitor can click into and
    # find empty. The clock is frozen just before the dates, so that nothing but
    # the hours decides.
    setup do
      freeze_clock(~U[2026-04-01 12:00:00Z])
    end

    test "an unavailable override closes a normally-available day", %{schedule: schedule} do
      open_weekday(schedule, 1)
      assert bookable?(@monday, schedule)

      insert(:availability_override,
        schedule: schedule,
        date: @monday,
        override_type: :unavailable,
        reason: "Public holiday"
      )

      refute bookable?(@monday, schedule)
    end

    test "a custom_hours override opens a normally-unavailable day", %{schedule: schedule} do
      insert(:availability_override,
        schedule: schedule,
        date: @saturday,
        override_type: :custom_hours,
        start_time: ~T[10:00:00],
        end_time: ~T[14:00:00]
      )

      assert bookable?(@saturday, schedule)
    end

    test "an available override with no hours leaves a normally-unavailable day closed", %{
      schedule: schedule
    } do
      insert(:availability_override,
        schedule: schedule,
        date: @saturday,
        override_type: :available
      )

      refute bookable?(@saturday, schedule)
      assert BusinessHours.owner_windows([@saturday], schedule.id, "Etc/UTC", %{}) == []
    end

    test "an available override keeps a day the weekly pattern has hours for open", %{
      schedule: schedule
    } do
      open_weekday(schedule, 6)

      insert(:availability_override,
        schedule: schedule,
        date: @saturday,
        override_type: :available
      )

      assert bookable?(@saturday, schedule)
    end

    test "with no override the weekly schedule decides", %{schedule: schedule} do
      open_weekday(schedule, 1)

      assert bookable?(@monday, schedule)
      refute bookable?(@saturday, schedule)
    end

    defp open_weekday(schedule, day_of_week) do
      {:ok, _day} =
        WeeklySchedule.upsert_day_availability(schedule.id, day_of_week, %{
          is_available: true,
          start_time: ~T[09:00:00],
          end_time: ~T[17:00:00]
        })
    end

    defp bookable?(date, schedule),
      do: Calculate.day_bookable_by_business_hours?(date, "Etc/UTC", %{schedule_id: schedule.id})
  end

  describe "owner_windows/4 with overrides" do
    test "unavailable override yields no window even when weekly schedule has hours", %{
      schedule: schedule
    } do
      WeeklySchedule.upsert_day_availability(schedule.id, 1, %{
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      })

      insert(:availability_override,
        schedule: schedule,
        date: @monday,
        override_type: :unavailable,
        reason: "Holiday"
      )

      assert BusinessHours.owner_windows([@monday], schedule.id, "Etc/UTC", %{}) == []
    end

    test "custom_hours override returns override times, ignoring weekly schedule", %{
      schedule: schedule
    } do
      WeeklySchedule.upsert_day_availability(schedule.id, 1, %{
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      })

      insert(:availability_override,
        schedule: schedule,
        date: @monday,
        override_type: :custom_hours,
        start_time: ~T[10:00:00],
        end_time: ~T[14:00:00]
      )

      assert [%{date: @monday, start_dt: start_dt, end_dt: end_dt}] =
               BusinessHours.owner_windows([@monday], schedule.id, "Etc/UTC", %{})

      assert DateTime.to_time(start_dt) == ~T[10:00:00]
      assert DateTime.to_time(end_dt) == ~T[14:00:00]
    end

    test "custom_hours override with ends_next_day resolves its end on the next date", %{
      schedule: schedule
    } do
      insert(:availability_override,
        schedule: schedule,
        date: @monday,
        override_type: :custom_hours,
        start_time: ~T[22:00:00],
        end_time: ~T[02:00:00],
        ends_next_day: true
      )

      assert [%{start_dt: start_dt, end_dt: end_dt}] =
               BusinessHours.owner_windows([@monday], schedule.id, "Etc/UTC", %{})

      assert DateTime.to_date(start_dt) == @monday
      assert DateTime.to_date(end_dt) == Date.add(@monday, 1)
      assert DateTime.to_time(end_dt) == ~T[02:00:00]
    end

    test "custom_hours override on a normally-unavailable day returns those hours", %{
      schedule: schedule
    } do
      insert(:availability_override,
        schedule: schedule,
        date: @saturday,
        override_type: :custom_hours,
        start_time: ~T[10:00:00],
        end_time: ~T[14:00:00]
      )

      assert [%{start_dt: start_dt, end_dt: end_dt}] =
               BusinessHours.owner_windows([@saturday], schedule.id, "Etc/UTC", %{})

      assert DateTime.to_time(start_dt) == ~T[10:00:00]
      assert DateTime.to_time(end_dt) == ~T[14:00:00]
    end

    test "no override falls through to weekly schedule", %{schedule: schedule} do
      WeeklySchedule.upsert_day_availability(schedule.id, 1, %{
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      })

      assert [%{start_dt: start_dt, end_dt: end_dt}] =
               BusinessHours.owner_windows([@monday], schedule.id, "Etc/UTC", %{})

      assert DateTime.to_time(start_dt) == ~T[09:00:00]
      assert DateTime.to_time(end_dt) == ~T[17:00:00]
    end

    test "no override on a day with no weekly schedule yields no window", %{schedule: schedule} do
      assert BusinessHours.owner_windows([@saturday], schedule.id, "Etc/UTC", %{}) == []
    end

    test "windows are instants in the owner's zone; the booker's zone plays no part", %{
      schedule: schedule
    } do
      insert(:availability_override,
        schedule: schedule,
        date: @monday,
        override_type: :custom_hours,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )

      # Owner in New York (EDT, UTC-4 in April): 09:00 local is 13:00 UTC.
      assert [%{start_dt: start_dt, end_dt: end_dt}] =
               BusinessHours.owner_windows([@monday], schedule.id, "America/New_York", %{})

      assert start_dt.time_zone == "America/New_York"
      assert DateTime.to_time(start_dt) == ~T[09:00:00]
      assert DateTime.compare(start_dt, ~U[2026-04-06 13:00:00Z]) == :eq
      assert DateTime.compare(end_dt, ~U[2026-04-06 21:00:00Z]) == :eq
    end
  end
end
