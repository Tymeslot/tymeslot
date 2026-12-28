defmodule Tymeslot.AvailabilityTestHelpers do
  @moduledoc """
  Helpers for availability-related tests to avoid repeated setup.
  """

  import Tymeslot.Factory

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Availability.AvailabilityScheduleSchema
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Availability.WeeklyAvailabilitySchema
  alias Tymeslot.Availability.WeeklySchedule
  alias Tymeslot.MeetingTestHelpers
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Utils.DateTimeUtils

  @default_day_attrs %{
    is_available: true,
    start_time: ~T[09:00:00],
    end_time: ~T[17:00:00]
  }

  # Narrower window (11:00–17:00) used by the display/booking consistency tests;
  # deliberately away from the day boundary so a booker's midnight never cuts
  # the window, which keeps the existing property about rules rather than day
  # boundaries; `OvernightDisplayBookingPropertyTest` covers those.
  @bookable_day_attrs %{
    is_available: true,
    start_time: ~T[11:00:00],
    end_time: ~T[17:00:00]
  }

  # Every day, around the clock. `Bookings.Create` refuses a time the host's
  # schedule does not offer, so a test whose subject is something other than
  # availability needs a host who offers everything.
  @open_day_attrs %{
    is_available: true,
    start_time: ~T[00:00:00],
    end_time: ~T[23:59:00]
  }

  @doc """
  Creates a profile plus a day availability record with defaults unless overridden.
  """
  @spec create_profile_with_day(integer(), map()) ::
          %{
            user: UserSchema.t(),
            profile: ProfileSchema.t(),
            schedule: AvailabilityScheduleSchema.t(),
            day: WeeklyAvailabilitySchema.t()
          }
  def create_profile_with_day(day_of_week \\ 1, day_attrs \\ %{}) do
    %{user: user, profile: profile} = MeetingTestHelpers.create_user_with_profile()
    schedule = insert_default_schedule(profile)

    {:ok, day} =
      WeeklySchedule.create_day_availability(
        schedule.id,
        day_of_week,
        Map.merge(@default_day_attrs, day_attrs)
      )

    %{user: user, profile: profile, schedule: schedule, day: day}
  end

  @doc """
  Creates a user, profile and default availability schedule with a weekday
  pattern guaranteed to surface slots.

  Returns the schedule and its id alongside the profile, because the slot engine
  is scoped by schedule rather than by profile.

  ## Options
    * `:timezone` - profile timezone (default `"Etc/UTC"`)
    * `:days`     - ISO weekdays made available (default `1..5`)
    * `:hours`    - `%{is_available:, start_time:, end_time:}` per day
      (default 11:00–17:00)
    * `:profile`  - further profile attrs (booking limits, etc.)
  """
  @spec create_bookable_profile(keyword()) :: %{
          user: UserSchema.t(),
          profile: ProfileSchema.t(),
          profile_id: integer(),
          schedule: AvailabilityScheduleSchema.t(),
          schedule_id: integer()
        }
  def create_bookable_profile(opts \\ []) do
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    days = Keyword.get(opts, :days, Enum.to_list(1..5))
    hours = Keyword.get(opts, :hours, @bookable_day_attrs)

    profile_attrs =
      opts
      |> Keyword.get(:profile, %{})
      |> Map.put(:timezone, timezone)

    %{user: user, profile: profile} = MeetingTestHelpers.create_user_with_profile(profile_attrs)

    schedule = insert_default_schedule(profile)

    for day_of_week <- days do
      {:ok, _day} = WeeklySchedule.create_day_availability(schedule.id, day_of_week, hours)
    end

    %{
      user: user,
      profile: profile,
      profile_id: profile.id,
      schedule: schedule,
      schedule_id: schedule.id
    }
  end

  # The profile factory inserts no schedule, so these helpers supply the default
  # one the booking page falls back to.
  defp insert_default_schedule(profile) do
    insert(:availability_schedule, profile: profile, is_default: true)
  end

  @doc """
  Gives an existing profile a default schedule open every day, around the clock.

  For tests that build their own user and profile but still need the booking
  path to accept whatever time they pick.
  """
  @spec open_schedule_for(ProfileSchema.t()) :: AvailabilityScheduleSchema.t()
  def open_schedule_for(profile) do
    schedule = insert_default_schedule(profile)

    for day_of_week <- 1..7 do
      {:ok, _day} =
        WeeklySchedule.create_day_availability(schedule.id, day_of_week, @open_day_attrs)
    end

    schedule
  end

  @doc """
  `create_bookable_profile/1` with the schedule open every day, around the clock.

  For booking tests whose subject is limits, guests or tracking rather than
  availability: the host offers whatever time the test picks, so the schedule
  never becomes the reason a booking is refused.
  """
  @spec create_always_bookable_profile(keyword()) :: %{
          user: UserSchema.t(),
          profile: ProfileSchema.t(),
          profile_id: integer(),
          schedule: AvailabilityScheduleSchema.t(),
          schedule_id: integer()
        }
  def create_always_bookable_profile(opts \\ []) do
    opts
    |> Keyword.put_new(:days, Enum.to_list(1..7))
    |> Keyword.put_new(:hours, @open_day_attrs)
    |> create_bookable_profile()
  end

  @doc """
  Returns a weekday at least `offset` days from today, skipping weekends. Far
  enough out that `min_advance_hours` / `max_advance_booking_days` never clip the
  offered slots.
  """
  @spec next_bookable_weekday(non_neg_integer()) :: Date.t()
  def next_bookable_weekday(offset \\ 10) do
    date = Date.add(Date.utc_today(), offset)

    case Date.day_of_week(date) do
      6 -> Date.add(date, 2)
      7 -> Date.add(date, 1)
      _weekday -> date
    end
  end

  @doc """
  Returns the first of `count` weekdays in a row, at least `offset` days from
  today, for a test that also reads the days after the one it starts from.
  """
  @spec first_of_bookable_weekdays(1..5, non_neg_integer()) :: Date.t()
  def first_of_bookable_weekdays(count, offset \\ 10) when count in 1..5 do
    date = next_bookable_weekday(offset)
    day = Date.day_of_week(date)

    # A run reaching past Friday starts on the Monday after instead.
    if day + count - 1 > 5, do: Date.add(date, 8 - day), else: date
  end

  @doc """
  The times the booking page offers, through its own pipeline.
  """
  @spec offered(ProfileSchema.t(), Date.t(), String.t() | integer(), keyword()) :: [map()]
  def offered(profile, date, duration, opts \\ []) do
    request = %{
      profile: profile,
      user_timezone: Keyword.get(opts, :timezone, profile.timezone),
      meeting_type: Keyword.get(opts, :meeting_type)
    }

    {:ok, slots} = Offer.slots_for_date(request, Date.to_iso8601(date), duration)
    slots
  end

  @doc """
  The clock time a slot label such as `"9:00 AM"` names, as
  `TimeSlots.format_datetime_slot/1` writes them. Raises on a label that does
  not parse.
  """
  @spec slot_time(String.t()) :: Time.t()
  def slot_time(label) do
    case DateTimeUtils.parse_time_string(label) do
      {:ok, time} -> time
      {:error, _reason} -> raise ArgumentError, "Invalid time slot: #{inspect(label)}"
    end
  end
end
